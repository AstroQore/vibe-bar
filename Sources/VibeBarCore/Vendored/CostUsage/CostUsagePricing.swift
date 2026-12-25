import Foundation

/// Thin facade over `PricingResolver.active`. The price tables
/// themselves live in `Resources/pricing.json` (bundled), an
/// optional cache at `~/.vibebar/pricing_cache.json` (refreshed by
/// `MultiSourcePricingRefresher`), and `PricingHardcoded.fallback` (used when
/// neither file is loadable — e.g. tests, or a corrupt cache).
///
/// Function signatures and return semantics are preserved verbatim
/// from the earlier hardcoded-dict implementation so every caller
/// (CostUsageScanner, the cost UI surfaces, tests) keeps working
/// without modification.
///
/// Two shapes exist for every provider:
///
/// - the original `…CostUSD(model:…)` entry points, which resolve the
///   active table themselves — used by the UI and by tests;
/// - a `models:` / `pricing:` pair that takes the already-resolved table
///   (or the already-resolved entry) — used by the cost scanner, which
///   resolves the table once per pass and memoises model normalisation
///   through `CostPricingContext`. Reading `PricingResolver.active` per
///   event took a lock and retained five dictionaries, twice, for each of
///   millions of events.
public enum CostUsagePricing {
    /// ISO date the pricing tables were last refreshed against
    /// upstream provider docs. Reflects the *currently loaded* data
    /// set (cache → bundle → hardcoded), so a stale cache is visible
    /// in Settings as a stale date.
    public static var pricingDataUpdatedAt: String {
        PricingResolver.active.updatedAt
    }

    /// Bump in `Resources/pricing.json` (and `PricingHardcoded`) when
    /// cost parsing or pricing semantics change in a way that makes
    /// persisted cost totals unsafe to max-merge with fresh scans.
    public static var calculationVersion: Int {
        PricingResolver.active.calculationVersion
    }

    /// Resolves the cost multiplier for a request: `1.0` unless it ran
    /// on the fast/priority tier, in which case the model's
    /// `fastMultiplier` applies (defaulting to `1.0` when the model has
    /// no published premium). Mirrors ccusage's `fast_multiplier`
    /// semantics so cost totals line up on fast-tier usage.
    static func fastFactor(_ isFast: Bool, _ fastMultiplier: Double?) -> Double {
        guard isFast else { return 1.0 }
        let multiplier = fastMultiplier ?? 1.0
        return multiplier > 0 ? multiplier : 1.0
    }

    /// Whether summed daily token columns contain enough information to
    /// reproduce request-level pricing exactly. Threshold and premium-tier
    /// models require request boundaries that legacy rollups no longer keep.
    static func canRepriceAggregate(tool: ToolType, model: String) -> Bool {
        let dataSet = PricingResolver.active
        switch tool {
        case .codex:
            let models = dataSet.providers.codex.models
            guard let pricing = models[normalizeCodexModel(model, models: models)] else {
                return false
            }
            return pricing.thresholdTokens == nil
                && (pricing.fastMultiplier ?? 1.0) == 1.0
                && pricing.ultrafast == nil
        case .claude:
            let models = dataSet.providers.claude.models
            guard let pricing = models[normalizeClaudeModel(model, models: models)] else {
                return false
            }
            return pricing.thresholdTokens == nil
                && (pricing.fastMultiplier ?? 1.0) == 1.0
        case .gemini:
            let models = dataSet.providers.gemini.models
            guard let pricing = models[normalizeGeminiModel(model, models: models)] else {
                return false
            }
            return pricing.thresholdTokens == nil
        case .grok:
            let models = dataSet.providers.grok.models
            guard let pricing = models[normalizeGrokModel(model, models: models)] else {
                return false
            }
            return pricing.thresholdTokens == nil
        case .antigravity:
            // Priced through the Gemini or Claude row it names, whose
            // long-context tier needs request boundaries.
            switch antigravityPricing(for: model, dataSet: dataSet) {
            case .gemini(let entry): return entry.thresholdTokens == nil
            case .claude(let entry): return entry.thresholdTokens == nil && (entry.fastMultiplier ?? 1.0) == 1.0
            case nil: return false
            }
        case .muse:
            let models = dataSet.providers.muse.models
            guard let pricing = models[normalizeMuseModel(model, models: models)] else {
                return false
            }
            return pricing.thresholdTokens == nil
        case .mistralVibe:
            let models = dataSet.providers.mistral.models
            guard let pricing = models[normalizeMistralModel(model, models: models)] else {
                return false
            }
            return pricing.thresholdTokens == nil
        case .devin:
            // Only Cognition's own rows reprice from a rollup; a model Devin
            // borrowed from another family may carry that family's tiers.
            let models = dataSet.providers.cognition.models
            guard let pricing = models[normalizeCognitionModel(model, models: models)] else {
                return false
            }
            return pricing.thresholdTokens == nil
        case .noQuotaHarness:
            // A Claude row may also carry a fast multiplier; only plain
            // single-tier rows reprice from a sum.
            switch noQuotaHarnessPricing(for: model, dataSet: dataSet) {
            case .claude(let entry): return entry.thresholdTokens == nil && (entry.fastMultiplier ?? 1.0) == 1.0
            case .codex(let entry):
                return entry.thresholdTokens == nil && (entry.fastMultiplier ?? 1.0) == 1.0 && entry.ultrafast == nil
            case .gemini(let entry): return entry.thresholdTokens == nil
            case .grok(let entry): return entry.thresholdTokens == nil
            case nil: return false
            }
        case .chatgptChat, .museAgent, .alibaba, .alibabaTokenPlan, .copilot, .zai, .minimax, .kimi,
             .cursor, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan,
             .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .vercelTokenPass,
             .kilo, .kiro, .ollama, .openRouter, .deepSeek, .typeSafe, .warp, .noQuotaHarness:
            return false
        }
    }

    // MARK: - Model-suffix patterns
    //
    // Compiled once. `String.range(of:options:.regularExpression)` builds a
    // fresh ICU matcher on every call, and model normalisation runs at least
    // once per usage event — millions of times in one cold scan.

    private enum Patterns {
        static let codexDated = regex(#"-\d{4}-\d{2}-\d{2}$"#)
        static let claudeVersioned = regex(#"-v\d+:\d+$"#)
        static let claudeDated = regex(#"-\d{8}$"#)
        static let geminiDated = regex(#"-(preview-)?\d{2,4}-\d{2}(-\d{2})?$"#)
        static let geminiRevision = regex(#"-\d{3}$"#)
        static let grokDated = regex(#"-(beta|preview|\d{4}-\d{2}-\d{2}|\d{4}-\d{2})$"#)

        private static func regex(_ pattern: String) -> NSRegularExpression? {
            try? NSRegularExpression(pattern: pattern)
        }
    }

    /// First match of `regex` in `string`, as a `String` range. Same
    /// semantics as `string.range(of: pattern, options: .regularExpression)`
    /// (both go through ICU via `NSRegularExpression`); a pattern that fails
    /// to compile degrades to "no match", exactly as the string API does.
    private static func firstMatchRange(
        _ regex: NSRegularExpression?,
        in string: String
    ) -> Range<String.Index>? {
        guard let regex else { return nil }
        let full = NSRange(string.startIndex..<string.endIndex, in: string)
        guard let match = regex.firstMatch(in: string, options: [], range: full) else {
            return nil
        }
        return Range(match.range, in: string)
    }

    // MARK: - Codex

    static func normalizeCodexModel(_ raw: String) -> String {
        normalizeCodexModel(raw, models: PricingResolver.active.providers.codex.models)
    }

    static func normalizeCodexModel(
        _ raw: String,
        models codex: [String: PricingDataSet.CodexEntry]
    ) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("openai/") {
            trimmed = String(trimmed.dropFirst("openai/".count))
        }
        if codex[trimmed] != nil { return trimmed }
        if let datedSuffix = firstMatchRange(Patterns.codexDated, in: trimmed) {
            let base = String(trimmed[..<datedSuffix.lowerBound])
            if codex[base] != nil { return base }
        }
        return trimmed
    }

    static func codexDisplayLabel(model: String) -> String? {
        let codex = PricingResolver.active.providers.codex.models
        return codex[normalizeCodexModel(model, models: codex)]?.displayLabel
    }

    /// Snapshot ids need their own published premium rate. Standard model
    /// normalization must not grant Ultrafast to an undocumented snapshot.
    static func hasCodexTierRate(model: String, serviceTier: String?, models: [String: PricingDataSet.CodexEntry]) -> Bool {
        guard normalizedCodexServiceTier(serviceTier) == "ultrafast" else { return true }
        var key = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.hasPrefix("openai/") { key.removeFirst("openai/".count) }
        return models[key]?.ultrafast != nil
    }

    static func codexCostUSD(
        model: String,
        inputTokens: Int,
        cachedInputTokens: Int,
        outputTokens: Int,
        isFast: Bool = false,
        serviceTier: String? = nil
    ) -> Double? {
        let codex = PricingResolver.active.providers.codex.models
        guard hasCodexTierRate(model: model, serviceTier: serviceTier, models: codex) else { return nil }
        guard let pricing = codex[normalizeCodexModel(model, models: codex)] else { return nil }
        return codexCostUSD(
            pricing: pricing,
            inputTokens: inputTokens,
            cachedInputTokens: cachedInputTokens,
            outputTokens: outputTokens,
            serviceTier: serviceTier ?? (isFast ? "fast" : nil)
        )
    }

    static func codexCostUSD(
        pricing: PricingDataSet.CodexEntry,
        inputTokens: Int,
        cachedInputTokens: Int,
        outputTokens: Int,
        isFast: Bool
    ) -> Double {
        codexCostUSD(pricing: pricing, inputTokens: inputTokens,
                     cachedInputTokens: cachedInputTokens, outputTokens: outputTokens,
                     serviceTier: isFast ? "fast" : nil) ?? 0
    }

    /// An explicit unknown tier, or an unavailable Ultrafast rate, stays
    /// unpriced rather than silently becoming the cheaper Standard rate.
    static func codexCostUSD(
        pricing: PricingDataSet.CodexEntry,
        inputTokens: Int,
        cachedInputTokens: Int,
        outputTokens: Int,
        serviceTier: String?
    ) -> Double? {
        let tier = normalizedCodexServiceTier(serviceTier)
        let rates: PricingDataSet.CodexRates
        let multiplier: Double
        switch tier {
        case nil, "standard", "default", "auto":
            rates = codexRates(pricing); multiplier = 1
        case "fast", "priority":
            rates = codexRates(pricing); multiplier = fastFactor(true, pricing.fastMultiplier)
        case "ultrafast":
            guard let ultrafast = pricing.ultrafast else { return nil }
            rates = ultrafast; multiplier = 1
        default: return nil
        }
        let cached = min(max(0, cachedInputTokens), max(0, inputTokens))
        let nonCached = max(0, inputTokens - cached)
        // OpenAI applies the context tier to the full request, including
        // output and cached input, when total input exceeds the boundary.
        let isLong = (rates.thresholdTokens ?? pricing.thresholdTokens).map { inputTokens > $0 } ?? false
        let inputRate = isLong ? (rates.inputAboveThreshold ?? (tier == "ultrafast" ? nil : rates.input)) : rates.input
        let outputRate = isLong ? (rates.outputAboveThreshold ?? (tier == "ultrafast" ? nil : rates.output)) : rates.output
        let cacheRate = isLong ? (rates.cacheReadAboveThreshold ?? (tier == "ultrafast" ? nil : rates.cacheRead)) : rates.cacheRead
        guard let inputRate, let outputRate,
              inputRate.isFinite, outputRate.isFinite, inputRate >= 0, outputRate >= 0
        else { return nil }
        if tier == "ultrafast", cached > 0, cacheRate == nil { return nil }
        let cachedRate = cacheRate ?? inputRate
        guard cachedRate.isFinite, cachedRate >= 0 else { return nil }
        return (Double(nonCached) * inputRate + Double(cached) * cachedRate
                + Double(max(0, outputTokens)) * outputRate) * multiplier
    }

    static func normalizedCodexServiceTier(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : normalized
    }

    /// Models a thread can call for auxiliary requests while the thread
    /// itself runs Ultrafast.
    static let codexUltrafastAuxiliaryModels: Set<String> = [
        "gpt-6-luna", "gpt-6.3-astra", "codex-auto-review", "gpt-6.1-terra"
    ]

    /// The tier one Codex request is billed at: the tier the request named
    /// itself (`explicit`), else the tier its thread ran on (`inherited`,
    /// from `turn_context` / `thread_settings_applied`). A thread can be
    /// Ultrafast while its auxiliary requests use a model without that
    /// mode; those stay undetermined (`nil`, standard estimate) instead of
    /// getting an invented Ultrafast multiplier. The ledger scanner
    /// (`CostUsageScanner.codexBillingTier`) and the session structure
    /// parser both call this, so both paths bill a request alike.
    static func codexBillingTier(
        explicit: String?,
        inherited: String?,
        model: String?,
        models: [String: PricingDataSet.CodexEntry]
    ) -> String? {
        if let explicit { return explicit }
        if inherited == "ultrafast", let model,
           codexUltrafastAuxiliaryModels.contains(model),
           models[model]?.ultrafast == nil {
            return nil
        }
        return inherited
    }

    private static func codexRates(_ entry: PricingDataSet.CodexEntry) -> PricingDataSet.CodexRates {
        .init(input: entry.input, output: entry.output, cacheRead: entry.cacheRead,
              cacheCreation: entry.cacheCreation, thresholdTokens: entry.thresholdTokens,
              inputAboveThreshold: entry.inputAboveThreshold, outputAboveThreshold: entry.outputAboveThreshold,
              cacheReadAboveThreshold: entry.cacheReadAboveThreshold,
              cacheCreationAboveThreshold: entry.cacheCreationAboveThreshold)
    }

    // MARK: - Claude

    static func normalizeClaudeModel(_ raw: String) -> String {
        normalizeClaudeModel(raw, models: PricingResolver.active.providers.claude.models)
    }

    static func normalizeClaudeModel(
        _ raw: String,
        models claude: [String: PricingDataSet.ClaudeEntry]
    ) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("anthropic.") {
            trimmed = String(trimmed.dropFirst("anthropic.".count))
        }
        if let lastDot = trimmed.lastIndex(of: "."),
           trimmed.contains("claude-")
        {
            let tail = String(trimmed[trimmed.index(after: lastDot)...])
            if tail.hasPrefix("claude-") {
                trimmed = tail
            }
        }
        if let vRange = firstMatchRange(Patterns.claudeVersioned, in: trimmed) {
            trimmed.removeSubrange(vRange)
        }
        if let baseRange = firstMatchRange(Patterns.claudeDated, in: trimmed) {
            let base = String(trimmed[..<baseRange.lowerBound])
            if claude[base] != nil { return base }
        }
        return trimmed
    }

    static func claudeCostUSD(
        model: String,
        inputTokens: Int,
        cacheReadInputTokens: Int,
        cacheCreationInputTokens: Int,
        outputTokens: Int,
        isFast: Bool = false,
        cacheCreation1hInputTokens: Int = 0
    ) -> Double? {
        let claude = PricingResolver.active.providers.claude.models
        guard let pricing = claude[normalizeClaudeModel(model, models: claude)] else { return nil }
        return claudeCostUSD(
            pricing: pricing,
            inputTokens: inputTokens,
            cacheReadInputTokens: cacheReadInputTokens,
            cacheCreationInputTokens: cacheCreationInputTokens,
            outputTokens: outputTokens,
            isFast: isFast,
            cacheCreation1hInputTokens: cacheCreation1hInputTokens
        )
    }

    /// Anthropic prices a one-hour cache write at twice the input rate (a
    /// five-minute write, the table's `cacheCreation`, at 1.25×): the
    /// published multiplier, applied to whichever input rate the request is
    /// billed at. https://platform.claude.com/docs/en/about-claude/pricing
    static let claudeOneHourCacheWriteMultiplier = 2.0

    /// `cacheCreationInputTokens` is every cache write;
    /// `cacheCreation1hInputTokens` the one-hour part of it (the rest are
    /// five-minute writes). A request whose whole prompt — fresh input,
    /// cache reads and writes — passes the long-context threshold is billed
    /// entirely at the long-context rates, not only its excess.
    static func claudeCostUSD(
        pricing: PricingDataSet.ClaudeEntry,
        inputTokens: Int,
        cacheReadInputTokens: Int,
        cacheCreationInputTokens: Int,
        outputTokens: Int,
        isFast: Bool,
        cacheCreation1hInputTokens: Int = 0
    ) -> Double {
        let input = max(0, inputTokens)
        let cacheRead = max(0, cacheReadInputTokens)
        let cacheWrite = max(0, cacheCreationInputTokens)
        let oneHour = min(max(0, cacheCreation1hInputTokens), cacheWrite)
        let fiveMinute = cacheWrite - oneHour
        let long = isLongContext(input + cacheRead + cacheWrite, threshold: pricing.thresholdTokens)
        func rate(_ base: Double, _ above: Double?) -> Double { long ? (above ?? base) : base }
        let inputRate = rate(pricing.input, pricing.inputAboveThreshold)
        let base = Double(input) * inputRate
            + Double(cacheRead) * rate(pricing.cacheRead, pricing.cacheReadAboveThreshold)
            + Double(fiveMinute) * rate(pricing.cacheCreation, pricing.cacheCreationAboveThreshold)
            + Double(oneHour) * inputRate * claudeOneHourCacheWriteMultiplier
            + Double(max(0, outputTokens)) * rate(pricing.output, pricing.outputAboveThreshold)
        return base * fastFactor(isFast, pricing.fastMultiplier)
    }

    /// Whether a request is billed at its model's long-context tier: its
    /// whole prompt (`promptTokens`, cached parts included) is over the
    /// threshold. Anthropic, Google and xAI all bill such a request at the
    /// higher rates in full, not just the tokens past the threshold.
    static func isLongContext(_ promptTokens: Int, threshold: Int?) -> Bool {
        guard let threshold else { return false }
        return promptTokens > threshold
    }

    // MARK: - Gemini

    static func normalizeGeminiModel(_ raw: String) -> String {
        normalizeGeminiModel(raw, models: PricingResolver.active.providers.gemini.models)
    }

    static func normalizeGeminiModel(
        _ raw: String,
        models gemini: [String: PricingDataSet.GeminiEntry]
    ) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("models/") {
            trimmed = String(trimmed.dropFirst("models/".count))
        }
        if gemini[trimmed] != nil { return trimmed }
        if let datedSuffix = firstMatchRange(Patterns.geminiDated, in: trimmed) {
            let base = String(trimmed[..<datedSuffix.lowerBound])
            if gemini[base] != nil { return base }
        }
        if let revSuffix = firstMatchRange(Patterns.geminiRevision, in: trimmed) {
            let base = String(trimmed[..<revSuffix.lowerBound])
            if gemini[base] != nil { return base }
        }
        let segments = trimmed.split(separator: "-")
        for end in stride(from: segments.count, through: 3, by: -1) {
            let candidate = segments.prefix(end).joined(separator: "-")
            if gemini[candidate] != nil { return candidate }
        }
        return trimmed
    }

    static func geminiDisplayLabel(model: String) -> String? {
        let gemini = PricingResolver.active.providers.gemini.models
        return gemini[normalizeGeminiModel(model, models: gemini)]?.displayLabel
    }

    static func geminiCostUSD(
        model: String,
        inputTokens: Int,
        cacheReadInputTokens: Int,
        outputTokens: Int
    ) -> Double? {
        let gemini = PricingResolver.active.providers.gemini.models
        guard let pricing = gemini[normalizeGeminiModel(model, models: gemini)] else { return nil }
        return geminiCostUSD(
            pricing: pricing,
            inputTokens: inputTokens,
            cacheReadInputTokens: cacheReadInputTokens,
            outputTokens: outputTokens
        )
    }

    static func geminiCostUSD(
        pricing: PricingDataSet.GeminiEntry,
        inputTokens: Int,
        cacheReadInputTokens: Int,
        outputTokens: Int
    ) -> Double {
        let cached = min(max(0, cacheReadInputTokens), max(0, inputTokens))
        let nonCached = max(0, inputTokens - cached)
        let output = max(0, outputTokens)
        // The whole request moves to the long-context rates once its prompt
        // (cached part included) is over the threshold.
        let long = isLongContext(max(0, inputTokens), threshold: pricing.thresholdTokens)
        func rate(_ base: Double, _ above: Double?) -> Double { long ? (above ?? base) : base }
        let cachedRate = pricing.cacheRead ?? pricing.input
        let cachedRateAbove = pricing.cacheReadAboveThreshold ?? pricing.inputAboveThreshold
        return Double(nonCached) * rate(pricing.input, pricing.inputAboveThreshold)
            + Double(cached) * rate(cachedRate, cachedRateAbove)
            + Double(output) * rate(pricing.output, pricing.outputAboveThreshold)
    }

    // MARK: - Grok

    static func normalizeGrokModel(_ raw: String) -> String {
        normalizeGrokModel(raw, models: PricingResolver.active.providers.grok.models)
    }

    static func normalizeGrokModel(
        _ raw: String,
        models grok: [String: PricingDataSet.GrokEntry]
    ) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("xai/") {
            trimmed = String(trimmed.dropFirst("xai/".count))
        }
        if grok[trimmed] != nil { return trimmed }
        if let datedRange = firstMatchRange(Patterns.grokDated, in: trimmed) {
            let base = String(trimmed[..<datedRange.lowerBound])
            if grok[base] != nil { return base }
        }
        let segments = trimmed.split(separator: "-")
        for end in stride(from: segments.count, through: 1, by: -1) {
            let candidate = segments.prefix(end).joined(separator: "-")
            if grok[candidate] != nil { return candidate }
        }
        return trimmed
    }

    static func grokDisplayLabel(model: String) -> String? {
        let grok = PricingResolver.active.providers.grok.models
        return grok[normalizeGrokModel(model, models: grok)]?.displayLabel
    }

    static func grokCostUSD(
        model: String,
        inputTokens: Int,
        cachedInputTokens: Int,
        outputTokens: Int,
        aggregate: Bool = false
    ) -> Double? {
        let grok = PricingResolver.active.providers.grok.models
        guard let pricing = grok[normalizeGrokModel(model, models: grok)] else { return nil }
        return grokCostUSD(
            pricing: pricing,
            inputTokens: inputTokens,
            cachedInputTokens: cachedInputTokens,
            outputTokens: outputTokens, aggregate: aggregate
        )
    }

    static func grokCostUSD(
        pricing: PricingDataSet.GrokEntry,
        inputTokens: Int,
        cachedInputTokens: Int,
        outputTokens: Int,
        aggregate: Bool = false
    ) -> Double {
        let cached = min(max(0, cachedInputTokens), max(0, inputTokens))
        let nonCached = max(0, inputTokens - cached)
        let cachedRate = pricing.cacheRead ?? pricing.input
        // The sum of several API calls gives no evidence that any single
        // call crossed the context boundary. Use the base rate estimate.
        let long = !aggregate && isLongContext(max(0, inputTokens), threshold: pricing.thresholdTokens)
        func rate(_ base: Double, _ above: Double?) -> Double { long ? (above ?? base) : base }
        return Double(nonCached) * rate(pricing.input, pricing.inputAboveThreshold)
            + Double(cached) * rate(cachedRate, pricing.cacheReadAboveThreshold ?? pricing.inputAboveThreshold)
            + Double(max(0, outputTokens)) * rate(pricing.output, pricing.outputAboveThreshold)
    }

    // MARK: - Muse Code

    /// Muse logs the bare API id (`muse-spark-1.3-contributor`); LiteLLM
    /// spells the same model `meta/muse-spark-1.3-contributor`. The
    /// contributor variants are separate rows — they bill at a tenth of
    /// the standard rate — so a suffix is never stripped to reach a base
    /// model's price.
    static func normalizeMuseModel(
        _ raw: String,
        models muse: [String: PricingDataSet.MuseEntry]
    ) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("meta/") {
            trimmed = String(trimmed.dropFirst("meta/".count))
        }
        return trimmed
    }

    static func museCostUSD(
        model: String,
        inputTokens: Int,
        cachedInputTokens: Int,
        outputTokens: Int
    ) -> Double? {
        let muse = PricingResolver.active.providers.muse.models
        guard let pricing = muse[normalizeMuseModel(model, models: muse)] else { return nil }
        return grokCostUSD(
            pricing: pricing,
            inputTokens: inputTokens,
            cachedInputTokens: cachedInputTokens,
            outputTokens: outputTokens
        )
    }

    // MARK: - Devin

    /// Devin logs Cognition's ids with their reasoning effort attached
    /// (`swe-2-high`); LiteLLM lists `cognition/swe-2`. The exact id wins, then
    /// the id without its effort suffix.
    static func normalizeCognitionModel(
        _ raw: String,
        models cognition: [String: PricingDataSet.CognitionEntry]
    ) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("cognition/") {
            trimmed = String(trimmed.dropFirst("cognition/".count))
        }
        if cognition[trimmed] != nil { return trimmed }
        var candidate = trimmed
        for suffix in ["-fast", "-max", "-xhigh", "-high", "-medium", "-low", "-thinking"]
        where candidate.hasSuffix(suffix) {
            candidate = String(candidate.dropLast(suffix.count))
            if cognition[candidate] != nil { return candidate }
        }
        return trimmed
    }

    /// A Devin request priced by its model through the pipeline: Cognition's
    /// own SWE rows first, then — for a model Devin ran from another lab — the
    /// family that model belongs to. `inputTokens` excludes the cached prefix;
    /// `cacheCreationTokens` is part of `cacheTokens`.
    static func devinCostUSD(
        dataSet: PricingDataSet = PricingResolver.active,
        model rawModel: String,
        inputTokens: Int,
        cacheTokens: Int,
        cacheCreationTokens: Int,
        outputTokens: Int
    ) -> Double? {
        let fresh = max(0, inputTokens)
        let cache = max(0, cacheTokens)
        let creation = min(max(0, cacheCreationTokens), cache)
        let output = max(0, outputTokens)
        let model = rawModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let cognition = dataSet.providers.cognition.models
        if let pricing = cognition[normalizeCognitionModel(model, models: cognition)] {
            return grokCostUSD(pricing: pricing, inputTokens: fresh + cache, cachedInputTokens: cache, outputTokens: output)
        }
        if model.hasPrefix("claude") {
            let models = dataSet.providers.claude.models
            guard let pricing = models[normalizeClaudeModel(model, models: models)] else { return nil }
            return claudeCostUSD(
                pricing: pricing, inputTokens: fresh, cacheReadInputTokens: cache - creation,
                cacheCreationInputTokens: creation, outputTokens: output, isFast: false
            )
        }
        if model.hasPrefix("gpt") || model.hasPrefix("o3") || model.hasPrefix("o4") || model.hasPrefix("codex") {
            let models = dataSet.providers.codex.models
            guard let pricing = models[normalizeCodexModel(model, models: models)] else { return nil }
            return codexCostUSD(
                pricing: pricing, inputTokens: fresh + cache, cachedInputTokens: cache,
                outputTokens: output, isFast: false
            )
        }
        if model.hasPrefix("gemini") {
            let models = dataSet.providers.gemini.models
            guard let pricing = models[normalizeGeminiModel(model, models: models)] else { return nil }
            return geminiCostUSD(
                pricing: pricing, inputTokens: fresh + cache, cacheReadInputTokens: cache, outputTokens: output
            )
        }
        if model.hasPrefix("grok") {
            let models = dataSet.providers.grok.models
            guard let pricing = models[normalizeGrokModel(model, models: models)] else { return nil }
            return grokCostUSD(pricing: pricing, inputTokens: fresh + cache, cachedInputTokens: cache, outputTokens: output)
        }
        let mistral = dataSet.providers.mistral.models
        if let pricing = mistral[normalizeMistralModel(model, models: mistral)] {
            return grokCostUSD(pricing: pricing, inputTokens: fresh + cache, cachedInputTokens: cache, outputTokens: output)
        }
        let muse = dataSet.providers.muse.models
        if let pricing = muse[normalizeMuseModel(model, models: muse)] {
            return grokCostUSD(pricing: pricing, inputTokens: fresh + cache, cachedInputTokens: cache, outputTokens: output)
        }
        return nil
    }

    // MARK: - Harnesses without a quota

    /// The price-table row a `ToolType.noQuotaHarness` model label resolves
    /// to. Those harnesses (DeepSeek Harness, OpenCode, WorkBuddy, CodeBuddy
    /// Code) run whatever model the user configures, so the label is
    /// `<provider>/<model>` as the store recorded it
    /// (`CostUsageScanner.noQuotaHarnessModelLabel`), and resolution is a
    /// lookup, never a guess:
    ///
    /// - a provider with its own price table (`anthropic`, `openai`,
    ///   `google`, `xai`, `mistral`, `meta`) is looked up in that table only;
    /// - a first-party provider Vibe Bar has no table for (DeepSeek, MiniMax,
    ///   Moonshot, Zhipu, Qwen, …) stays unpriced;
    /// - any other leading component (a gateway such as `openrouter`, a
    ///   user's own proxy, `ollama`) is peeled off and the rest resolved the
    ///   same way, ending at the model id's own family (`claude-…`,
    ///   `gpt-…`, `gemini-…`, `grok-…`, Mistral's ids).
    ///
    /// Anything else is `nil`: the request is stored unpriced and counted in
    /// `unpricedRequests` until a table knows the model.
    enum NoQuotaHarnessPricing {
        case claude(PricingDataSet.ClaudeEntry)
        case codex(PricingDataSet.CodexEntry)
        case gemini(PricingDataSet.GeminiEntry)
        case grok(PricingDataSet.GrokEntry)

        var thresholdTokens: Int? {
            switch self {
            case .claude(let entry): entry.thresholdTokens
            case .codex(let entry): entry.thresholdTokens
            case .gemini(let entry): entry.thresholdTokens
            case .grok(let entry): entry.thresholdTokens
            }
        }
    }

    /// The tables a no-quota harness's label can be tried against. The raw
    /// values are `ProviderCatalog.noQuotaLabelCandidateFamilies` ids (`PriceFamilyID`).
    enum NoQuotaPriceTable: String, CaseIterable, Sendable {
        case claude, codex, gemini, grok, mistral, muse
    }

    /// Which table a no-quota label is tried against, and the model id looked
    /// up there. A candidate, not a price: the id may still be missing from
    /// the table.
    struct NoQuotaPriceCandidate: Equatable, Sendable {
        let table: NoQuotaPriceTable
        let modelID: String
    }

    /// Model providers and the table that prices them — the catalogue's
    /// `PriceFamily.noQuotaProviderAliases`.
    private static let tableByProvider: [String: NoQuotaPriceTable] = {
        var table: [String: NoQuotaPriceTable] = [:]
        for family in ProviderCatalog.priceFamilies {
            guard let priced = NoQuotaPriceTable(rawValue: family.id.rawValue) else { continue }
            for alias in family.noQuotaProviderAliases { table[alias] = priced }
        }
        return table
    }()

    /// First-party providers with no price table here. Their models stay
    /// unpriced rather than borrowing another family's rates.
    private static let unpricedProviders = Set(ProviderCatalog.unpricedModelProviders)

    /// A bare model id's table — the catalogue's
    /// `PriceFamily.noQuotaModelIDPrefixes`, a plain prefix test.
    private static let tableByModelPrefix: [(prefix: String, table: NoQuotaPriceTable)] =
        ProviderCatalog.priceFamilies.flatMap { family -> [(prefix: String, table: NoQuotaPriceTable)] in
            guard let priced = NoQuotaPriceTable(rawValue: family.id.rawValue) else { return [] }
            return family.noQuotaModelIDPrefixes.map { (prefix: $0, table: priced) }
        }

    private static func table(forModelID model: String) -> NoQuotaPriceTable? {
        tableByModelPrefix.first { model.hasPrefix($0.prefix) }?.table
    }

    /// The candidate table for a no-quota label: pure, no price data read.
    ///
    /// The label is trimmed and lowercased. A leading `<provider>/` that is a
    /// catalogue alias selects its table and the rest is the model id (an
    /// alias wins over the model id's own prefix: `openai/claude-x` is tried
    /// in Codex's table); an unpriced provider ends at `nil`; any other
    /// leading component (a gateway, a proxy) is peeled off, at most four
    /// hops. A bare model id selects by prefix. An empty model id is `nil`.
    static func noQuotaPriceCandidate(for label: String) -> NoQuotaPriceCandidate? {
        var remainder = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var resolved: NoQuotaPriceTable?
        // At most a few gateway hops; a label is never deeper than that.
        for _ in 0..<4 {
            guard let slash = remainder.firstIndex(of: "/") else {
                resolved = table(forModelID: remainder)
                break
            }
            let provider = String(remainder[..<slash])
            let rest = String(remainder[remainder.index(after: slash)...])
            if let known = tableByProvider[provider] {
                resolved = known
                remainder = rest
                break
            }
            if unpricedProviders.contains(provider) { return nil }
            remainder = rest
        }
        guard let resolved, !remainder.isEmpty else { return nil }
        return NoQuotaPriceCandidate(table: resolved, modelID: remainder)
    }

    static func noQuotaHarnessPricing(
        for label: String,
        dataSet: PricingDataSet = PricingResolver.active
    ) -> NoQuotaHarnessPricing? {
        guard let candidate = noQuotaPriceCandidate(for: label) else { return nil }
        let remainder = candidate.modelID
        let providers = dataSet.providers
        switch candidate.table {
        case .claude:
            return providers.claude.models[normalizeClaudeModel(remainder, models: providers.claude.models)].map { .claude($0) }
        case .codex:
            return providers.codex.models[normalizeCodexModel(remainder, models: providers.codex.models)].map { .codex($0) }
        case .gemini:
            return providers.gemini.models[normalizeGeminiModel(remainder, models: providers.gemini.models)].map { .gemini($0) }
        case .grok:
            return providers.grok.models[normalizeGrokModel(remainder, models: providers.grok.models)].map { .grok($0) }
        case .mistral:
            return providers.mistral.models[normalizeMistralModel(remainder, models: providers.mistral.models)].map { .grok($0) }
        case .muse:
            return providers.muse.models[normalizeMuseModel(remainder, models: providers.muse.models)].map { .grok($0) }
        }
    }

    /// One request of a `ToolType.noQuotaHarness` row. `inputTokens` is the
    /// uncached input; `outputTokens` already includes reasoning. A cache
    /// write is billed as one where the family has the rate (Claude) and as
    /// uncached input everywhere else.
    static func noQuotaHarnessCostUSD(
        dataSet: PricingDataSet = PricingResolver.active,
        model: String,
        inputTokens: Int,
        cacheReadTokens: Int,
        cacheWriteTokens: Int,
        outputTokens: Int
    ) -> Double? {
        let fresh = max(0, inputTokens)
        let read = max(0, cacheReadTokens)
        let write = max(0, cacheWriteTokens)
        let output = max(0, outputTokens)
        switch noQuotaHarnessPricing(for: model, dataSet: dataSet) {
        case .claude(let entry):
            return claudeCostUSD(
                pricing: entry, inputTokens: fresh, cacheReadInputTokens: read,
                cacheCreationInputTokens: write, outputTokens: output, isFast: false
            )
        case .codex(let entry):
            return codexCostUSD(
                pricing: entry, inputTokens: fresh + write + read, cachedInputTokens: read,
                outputTokens: output, serviceTier: nil
            )
        case .gemini(let entry):
            return geminiCostUSD(
                pricing: entry, inputTokens: fresh + write + read, cacheReadInputTokens: read,
                outputTokens: output
            )
        case .grok(let entry):
            return grokCostUSD(
                pricing: entry, inputTokens: fresh + write + read, cachedInputTokens: read,
                outputTokens: output
            )
        case nil:
            return nil
        }
    }

    // MARK: - Mistral Vibe

    /// Mistral Vibe logs the La Plateforme id its alias resolves to
    /// (`mistral-vibe-cli-latest`); LiteLLM spells the same model
    /// `mistral/mistral-vibe-cli-latest`.
    static func normalizeMistralModel(
        _ raw: String,
        models mistral: [String: PricingDataSet.MistralEntry]
    ) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("mistral/") {
            trimmed = String(trimmed.dropFirst("mistral/".count))
        }
        return trimmed
    }

    static func mistralCostUSD(
        model: String,
        inputTokens: Int,
        cachedInputTokens: Int,
        outputTokens: Int
    ) -> Double? {
        let mistral = PricingResolver.active.providers.mistral.models
        guard let pricing = mistral[normalizeMistralModel(model, models: mistral)] else { return nil }
        return grokCostUSD(
            pricing: pricing,
            inputTokens: inputTokens,
            cachedInputTokens: cachedInputTokens,
            outputTokens: outputTokens
        )
    }

    // MARK: - AntiGravity

    static func normalizeAntigravityModel(_ raw: String) -> String {
        normalizeAntigravityModel(raw, models: PricingResolver.active.providers.antigravity.models)
    }

    static func normalizeAntigravityModel(
        _ raw: String,
        models antigravity: [String: PricingDataSet.AntigravityEntry]
    ) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if antigravity[trimmed] != nil { return trimmed }
        if trimmed.contains("opus") { return "antigravity-claude-opus" }
        if trimmed.contains("haiku") { return "antigravity-claude-haiku" }
        if trimmed.contains("sonnet") || trimmed.contains("claude") {
            return "antigravity-claude-sonnet"
        }
        if trimmed.contains("flash-lite") || trimmed.contains("flash") {
            return "antigravity-gemini-flash"
        }
        if trimmed.contains("pro") || trimmed.contains("gemini") {
            return "antigravity-gemini-pro"
        }
        return "antigravity-default"
    }

    static func antigravityDisplayLabel(model: String) -> String? {
        let antigravity = PricingResolver.active.providers.antigravity.models
        return antigravity[normalizeAntigravityModel(model, models: antigravity)]?.displayLabel
    }

    /// The real price list an AntiGravity request is billed against: the
    /// Gemini or Claude row of the model it ran, never the flat
    /// `antigravity-*` shadow rates (which priced every Gemini model alike).
    enum AntigravityPricing {
        case gemini(PricingDataSet.GeminiEntry)
        case claude(PricingDataSet.ClaudeEntry)
    }

    /// AntiGravity names a model by its label — `Gemini 3.8 Flash (High)`,
    /// `Gemini 4 Carbon (Medium)`, `Claude Sonnet 4.6 (Thinking)` — or, for
    /// older turns, by an id (`gemini-3-flash-…`). The effort suffix is not
    /// part of the model; the rest names a Gemini or Claude price row
    /// (`gemini-3.8-flash`, `gemini-4-carbon`). A model the price lists do
    /// not know — or an unresolved placeholder id — stays unpriced, and the
    /// ledger counts it as such, rather than taking a stand-in rate.
    static func antigravityPricing(
        for raw: String,
        dataSet: PricingDataSet = PricingResolver.active
    ) -> AntigravityPricing? {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let paren = name.firstIndex(of: "(") {
            name = String(name[..<paren]).trimmingCharacters(in: .whitespaces)
        }
        name = name.split(whereSeparator: { $0 == " " || $0 == "_" }).joined(separator: "-")
        if name.hasPrefix("gemini") {
            let models = dataSet.providers.gemini.models
            return models[normalizeGeminiModel(name, models: models)].map(AntigravityPricing.gemini)
        }
        if name.hasPrefix("claude") {
            let models = dataSet.providers.claude.models
            if let entry = models[normalizeClaudeModel(name, models: models)] { return .claude(entry) }
            let dashed = name.replacingOccurrences(of: ".", with: "-")
            return models[normalizeClaudeModel(dashed, models: models)].map(AntigravityPricing.claude)
        }
        return nil
    }

    /// The name an AntiGravity request is stored and priced under.
    ///
    /// A request carries up to three names: the label AntiGravity shows
    /// ("Gemini 4 Neon (Medium)"), an internal id a learned label resolves,
    /// and the id it was routed to (`gemini-4-neon`), which is the price
    /// list's own key. The label is kept while it prices. When it does not —
    /// AntiGravity began writing "Gemini Neon (Medium)", with no generation
    /// — and the routed id does, the request is stored under the routed id
    /// written the way AntiGravity writes a label ("Gemini 4 Neon"), with the
    /// label's effort kept in parentheses. That is the name the same model
    /// had before, so its rows stay together, and it prices exactly here and
    /// wherever the row is priced again from its stored name. An unresolved
    /// internal id falls back to the routed id as before.
    static func antigravityStoredName(
        label: String, routed: String?, dataSet: PricingDataSet = PricingResolver.active
    ) -> String {
        guard let routed, !routed.isEmpty, routed != label else { return label }
        if label.hasPrefix("MODEL_") { return routed }
        // Only a routed id that is itself a key of the price list is exact:
        // a router alias such as `gemini-3-flash-a` normalises to a row and
        // names a different model than the one that served the request.
        let key = routed.lowercased()
        guard antigravityPricing(for: label, dataSet: dataSet) == nil,
              dataSet.providers.gemini.models[key] != nil || dataSet.providers.claude.models[key] != nil
        else { return label }
        let words = routed.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        var name = antigravityPricing(for: words, dataSet: dataSet) != nil ? words : routed
        if let open = label.lastIndex(of: "("), label.hasSuffix(")") { name += " " + label[open...] }
        return name
    }

    /// `inputTokens` is the fresh prompt (no cache reads in it).
    static func antigravityCostUSD(
        model: String,
        inputTokens: Int,
        cacheReadInputTokens: Int,
        cacheCreationInputTokens: Int,
        outputTokens: Int,
        dataSet: PricingDataSet = PricingResolver.active
    ) -> Double? {
        switch antigravityPricing(for: model, dataSet: dataSet) {
        case .gemini(let entry):
            return geminiCostUSD(
                pricing: entry,
                inputTokens: max(0, inputTokens) + max(0, cacheReadInputTokens) + max(0, cacheCreationInputTokens),
                cacheReadInputTokens: max(0, cacheReadInputTokens),
                outputTokens: outputTokens
            )
        case .claude(let entry):
            return claudeCostUSD(
                pricing: entry,
                inputTokens: inputTokens,
                cacheReadInputTokens: cacheReadInputTokens,
                cacheCreationInputTokens: cacheCreationInputTokens,
                outputTokens: outputTokens,
                isFast: false
            )
        case nil:
            return nil
        }
    }

    static func antigravityCostUSD(
        pricing: PricingDataSet.AntigravityEntry,
        inputTokens: Int,
        cacheReadInputTokens: Int,
        cacheCreationInputTokens: Int,
        outputTokens: Int
    ) -> Double {
        Double(max(0, inputTokens)) * pricing.input
            + Double(max(0, cacheReadInputTokens)) * pricing.cacheRead
            + Double(max(0, cacheCreationInputTokens)) * pricing.cacheCreation
            + Double(max(0, outputTokens)) * pricing.output
    }
}

/// One cost scan pass's view of the pricing tables.
///
/// Two jobs, both about not repeating work per event:
///
/// 1. `PricingResolver.active` is read **once**, at the top of the pass.
///    Every event in the resulting snapshot is therefore priced against
///    one consistent table (which `CostUsageService` already arranges at
///    the pass boundary), and the per-event lock + dictionary retains are
///    gone.
/// 2. Model-name normalisation is memoised per provider. A scan sees a
///    handful of distinct model strings across millions of events, and
///    normalisation trims, lowercases, and runs suffix regexes.
///
/// Deliberately *not* a shared singleton: a pass-scoped memo cannot go
/// stale when the pricing catalog is swapped, so there is no invalidation
/// to get wrong. One instance is created per `CostUsageScanner.scan` and
/// used only from that pass.
final class CostPricingContext {
    let dataSet: PricingDataSet

    private var codexNames: [String: String] = [:]
    private var claudeNames: [String: String] = [:]
    private var geminiNames: [String: String] = [:]
    private var grokNames: [String: String] = [:]
    private var antigravityNames: [String: String] = [:]
    private var museNames: [String: String] = [:]
    private var mistralNames: [String: String] = [:]

    init(dataSet: PricingDataSet = PricingResolver.active) {
        self.dataSet = dataSet
    }

    func codexEntry(for model: String, serviceTier: String? = nil) -> PricingDataSet.CodexEntry? {
        let models = dataSet.providers.codex.models
        guard CostUsagePricing.hasCodexTierRate(model: model, serviceTier: serviceTier, models: models) else { return nil }
        if let hit = codexNames[model] { return models[hit] }
        let name = CostUsagePricing.normalizeCodexModel(model, models: models)
        codexNames[model] = name
        return models[name]
    }

    func claudeEntry(for model: String) -> PricingDataSet.ClaudeEntry? {
        let models = dataSet.providers.claude.models
        if let hit = claudeNames[model] { return models[hit] }
        let name = CostUsagePricing.normalizeClaudeModel(model, models: models)
        claudeNames[model] = name
        return models[name]
    }

    func geminiEntry(for model: String) -> PricingDataSet.GeminiEntry? {
        let models = dataSet.providers.gemini.models
        if let hit = geminiNames[model] { return models[hit] }
        let name = CostUsagePricing.normalizeGeminiModel(model, models: models)
        geminiNames[model] = name
        return models[name]
    }

    func grokEntry(for model: String) -> PricingDataSet.GrokEntry? {
        let models = dataSet.providers.grok.models
        if let hit = grokNames[model] { return models[hit] }
        let name = CostUsagePricing.normalizeGrokModel(model, models: models)
        grokNames[model] = name
        return models[name]
    }

    func museEntry(for model: String) -> PricingDataSet.MuseEntry? {
        let models = dataSet.providers.muse.models
        if let hit = museNames[model] { return models[hit] }
        let name = CostUsagePricing.normalizeMuseModel(model, models: models)
        museNames[model] = name
        return models[name]
    }

    func mistralEntry(for model: String) -> PricingDataSet.MistralEntry? {
        let models = dataSet.providers.mistral.models
        if let hit = mistralNames[model] { return models[hit] }
        let name = CostUsagePricing.normalizeMistralModel(model, models: models)
        mistralNames[model] = name
        return models[name]
    }

    func antigravityEntry(for model: String) -> PricingDataSet.AntigravityEntry? {
        let models = dataSet.providers.antigravity.models
        if let hit = antigravityNames[model] { return models[hit] }
        let name = CostUsagePricing.normalizeAntigravityModel(model, models: models)
        antigravityNames[model] = name
        return models[name]
    }
}
