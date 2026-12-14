import Foundation

/// Hardcoded floor for `PricingResolver`. The bundled `pricing.json`
/// is the *real* source of truth in production builds, but tests
/// (and any pathological "bundle resource missing at runtime" case)
/// need a viable fallback so cost calculations don't silently start
/// returning `nil` for every model.
///
/// Keep this in sync with `Resources/pricing.json` when adding new
/// models. The PR template review checklist covers this; if a future
/// agent forgets, the new tests in `PricingResolverTests` will fail
/// because the loaded data set won't match the hardcoded one for
/// known models.
enum PricingHardcoded {
    // calculationVersion gates `CostHistoryStore`: changing it WIPES the
    // user's entire accumulated daily history — including days whose
    // session files have since rotated off disk and can never be
    // re-scanned. The fast-tier multiplier only ever *raises* a day's
    // cost, and `CostHistoryStore.mergeSeries` max-merges fresh scans
    // over stored days, so on-disk days self-correct upward without a
    // bump. Do NOT bump this for additive / re-derivable pricing changes
    // (new models, higher multipliers); reserve it for changes where a
    // day's cost could legitimately *decrease* and stale higher values
    // must be discarded.
    static let fallback: PricingDataSet = PricingDataSet(
        schemaVersion: PricingDataSet.currentSchemaVersion,
        updatedAt: "2026-09-30",
        calculationVersion: 5,
        providers: PricingDataSet.Providers(
            codex: codex,
            claude: claude,
            gemini: gemini,
            grok: grok,
            antigravity: antigravity,
            muse: muse,
            mistral: mistral,
            cognition: cognition
        )
    )

    private static let codex = PricingDataSet.ProviderTable<PricingDataSet.CodexEntry>(
        displayName: "OpenAI",
        models: [
            "gpt-5":               .init(input: 1.25e-6, output: 1e-5,    cacheRead: 1.25e-7),
            "gpt-5-codex":         .init(input: 1.25e-6, output: 1e-5,    cacheRead: 1.25e-7),
            "gpt-5-mini":          .init(input: 2.5e-7,  output: 2e-6,    cacheRead: 2.5e-8),
            "gpt-5-nano":          .init(input: 5e-8,    output: 4e-7,    cacheRead: 5e-9),
            "gpt-5-pro":           .init(input: 1.5e-5,  output: 1.2e-4,  cacheRead: nil),
            "gpt-5.1":             .init(input: 1.25e-6, output: 1e-5,    cacheRead: 1.25e-7),
            "gpt-5.1-codex":       .init(input: 1.25e-6, output: 1e-5,    cacheRead: 1.25e-7),
            "gpt-5.1-codex-max":   .init(input: 1.25e-6, output: 1e-5,    cacheRead: 1.25e-7),
            "gpt-5.1-codex-mini":  .init(input: 2.5e-7,  output: 2e-6,    cacheRead: 2.5e-8),
            "gpt-5.2":             .init(input: 1.75e-6, output: 1.4e-5,  cacheRead: 1.75e-7),
            "gpt-5.2-codex":       .init(input: 1.75e-6, output: 1.4e-5,  cacheRead: 1.75e-7),
            "gpt-5.2-pro":         .init(input: 2.1e-5,  output: 1.68e-4, cacheRead: nil),
            "gpt-5.3-codex":       .init(input: 1.75e-6, output: 1.4e-5,  cacheRead: 1.75e-7, fastMultiplier: 2.0),
            "gpt-5.3-codex-spark": .init(input: 0,       output: 0,       cacheRead: 0,
                                         displayLabel: "Research Preview"),
            "gpt-5.4":             .init(input: 2.5e-6,  output: 1.5e-5,  cacheRead: 2.5e-7, fastMultiplier: 2.0),
            "gpt-5.4-mini":        .init(input: 7.5e-7,  output: 4.5e-6,  cacheRead: 7.5e-8),
            "gpt-5.4-nano":        .init(input: 2e-7,    output: 1.25e-6, cacheRead: 2e-8),
            "gpt-5.4-pro":         .init(input: 3e-5,    output: 1.8e-4,  cacheRead: nil),
            "gpt-5.5":             .init(input: 5e-6,    output: 3e-5,    cacheRead: 5e-7, fastMultiplier: 2.5),
            "gpt-5.5-pro":         .init(input: 3e-5,    output: 1.8e-4,  cacheRead: nil),
            "gpt-6.2-sol": .init(
                input: 2e-06,
                output: 1e-05,
                cacheRead: 1e-07,
                cacheCreation: 2.5e-06,
                thresholdTokens: 272000,
                inputAboveThreshold: 4e-06,
                outputAboveThreshold: 1.5e-05,
                cacheReadAboveThreshold: 2e-07,
                cacheCreationAboveThreshold: 5e-06,
                fastMultiplier: 2,
                ultrafast: .init(
                    input: 6e-06,
                    output: 3e-05,
                    cacheRead: 3e-07,
                    cacheCreation: 7.5e-06,
                    thresholdTokens: 272000,
                    inputAboveThreshold: 1.2e-05,
                    outputAboveThreshold: 4.5e-05,
                    cacheReadAboveThreshold: 6e-07,
                    cacheCreationAboveThreshold: 1.5e-05
                )
            ),
            "gpt-6.1-terra": .init(
                input: 1e-06,
                output: 5e-06,
                cacheRead: 5e-08,
                cacheCreation: 1.25e-06,
                thresholdTokens: 272000,
                inputAboveThreshold: 2e-06,
                outputAboveThreshold: 7.5e-06,
                cacheReadAboveThreshold: 1e-07,
                cacheCreationAboveThreshold: 2.5e-06,
                fastMultiplier: 2
            ),
            "gpt-6.2-astra": .init(
                input: 8e-06,
                output: 4e-05,
                cacheRead: 4e-07,
                cacheCreation: 1e-05,
                thresholdTokens: 272000,
                inputAboveThreshold: 1.6e-05,
                outputAboveThreshold: 6e-05,
                cacheReadAboveThreshold: 8e-07,
                cacheCreationAboveThreshold: 2e-05,
                fastMultiplier: 2,
                ultrafast: .init(
                    input: 2.4e-05,
                    output: 0.00012,
                    cacheRead: 1.2e-06,
                    cacheCreation: 3e-05,
                    thresholdTokens: 272000,
                    inputAboveThreshold: 4.8e-05,
                    outputAboveThreshold: 0.00018,
                    cacheReadAboveThreshold: 2.4e-06,
                    cacheCreationAboveThreshold: 6e-05
                )
            ),
            "gpt-6.3-astra": .init(
                input: 8e-06,
                output: 4e-05,
                cacheRead: 4e-07,
                cacheCreation: 1e-05,
                thresholdTokens: 272000,
                inputAboveThreshold: 1.6e-05,
                outputAboveThreshold: 6e-05,
                cacheReadAboveThreshold: 8e-07,
                cacheCreationAboveThreshold: 2e-05,
                fastMultiplier: 2
            ),
            "codex-auto-review": .init(
                input: 2e-07,
                output: 1.2e-06,
                cacheRead: 2e-08,
                cacheCreation: 2.5e-07,
                thresholdTokens: 272000,
                inputAboveThreshold: 4e-07,
                outputAboveThreshold: 1.8e-06,
                cacheReadAboveThreshold: 4e-08,
                cacheCreationAboveThreshold: 5e-07,
                fastMultiplier: 2,
                displayLabel: "Codex Auto Review"
            ),
            "gpt-6-sol":           .init(input: 2e-6, output: 10e-6, cacheRead: 0.2e-6, cacheCreation: 2.5e-6,
                                        thresholdTokens: 272_000, inputAboveThreshold: 4e-6,
                                        outputAboveThreshold: 15e-6, cacheReadAboveThreshold: 0.4e-6,
                                        cacheCreationAboveThreshold: 5e-6, fastMultiplier: 2),
            "gpt-6.1-sol":         .init(input: 2e-6, output: 10e-6, cacheRead: 0.1e-6, cacheCreation: 2.5e-6,
                                        thresholdTokens: 272_000, inputAboveThreshold: 4e-6,
                                        outputAboveThreshold: 15e-6, cacheReadAboveThreshold: 0.2e-6,
                                        cacheCreationAboveThreshold: 5e-6, fastMultiplier: 2),
            "gpt-6-luna":          .init(input: 0.1e-6, output: 0.5e-6, cacheRead: 0.01e-6, cacheCreation: 0.125e-6,
                                        thresholdTokens: 272_000, inputAboveThreshold: 0.2e-6,
                                        outputAboveThreshold: 0.75e-6, cacheReadAboveThreshold: 0.02e-6,
                                        cacheCreationAboveThreshold: 0.25e-6, fastMultiplier: 2),
            "gpt-6-astra":         .init(input: 10e-6, output: 50e-6, cacheRead: 1e-6, cacheCreation: 12.5e-6,
                                        thresholdTokens: 272_000, inputAboveThreshold: 20e-6,
                                        outputAboveThreshold: 75e-6, cacheReadAboveThreshold: 2e-6,
                                        cacheCreationAboveThreshold: 25e-6, fastMultiplier: 2,
                                        ultrafast: .init(input: 60e-6, output: 300e-6, cacheRead: 6e-6, cacheCreation: 75e-6,
                                                         thresholdTokens: 272_000, inputAboveThreshold: 120e-6,
                                                         outputAboveThreshold: 450e-6, cacheReadAboveThreshold: 12e-6,
                                                         cacheCreationAboveThreshold: 150e-6))
        ]
    )

    private static let claude = PricingDataSet.ProviderTable<PricingDataSet.ClaudeEntry>(
        displayName: "Anthropic",
        models: [
            "claude-haiku-4-5-20251001": .init(
                input: 1e-6, output: 5e-6,
                cacheCreation: 1.25e-6, cacheRead: 1e-7),
            "claude-haiku-4-5": .init(
                input: 1e-6, output: 5e-6,
                cacheCreation: 1.25e-6, cacheRead: 1e-7),
            "claude-opus-4-5-20251101": .init(
                input: 5e-6, output: 2.5e-5,
                cacheCreation: 6.25e-6, cacheRead: 5e-7),
            "claude-opus-5-5": .init(
                input: 4e-06,
                output: 2e-05,
                cacheCreation: 5e-06,
                cacheRead: 2e-07,
                fastMultiplier: 2
            ),
            "claude-sonnet-5-5": .init(
                input: 2e-06,
                output: 1e-05,
                cacheCreation: 2.5e-06,
                cacheRead: 1e-07
            ),
            "claude-fable-5-2": .init(
                input: 8e-06,
                output: 4e-05,
                cacheCreation: 1e-05,
                cacheRead: 2e-07,
                fastMultiplier: 2
            ),
            "claude-haiku-5-5": .init(
                input: 1e-07,
                output: 5e-07,
                cacheCreation: 1.25e-07,
                cacheRead: 1e-08,
                thresholdTokens: 100000,
                inputAboveThreshold: 5e-07,
                outputAboveThreshold: 2.5e-06,
                cacheCreationAboveThreshold: 6.25e-07,
                cacheReadAboveThreshold: 5.0000000000000004e-08
            ),
            "claude-opus-4-5": .init(
                input: 5e-6, output: 2.5e-5,
                cacheCreation: 6.25e-6, cacheRead: 5e-7),
            "claude-opus-4-6-20260205": .init(
                input: 5e-6, output: 2.5e-5,
                cacheCreation: 6.25e-6, cacheRead: 5e-7,
                fastMultiplier: 6.0),
            "claude-opus-4-6": .init(
                input: 5e-6, output: 2.5e-5,
                cacheCreation: 6.25e-6, cacheRead: 5e-7,
                fastMultiplier: 6.0),
            "claude-opus-4-7": .init(
                input: 5e-6, output: 2.5e-5,
                cacheCreation: 6.25e-6, cacheRead: 5e-7,
                fastMultiplier: 6.0),
            "claude-opus-4-8": .init(
                input: 5e-6, output: 2.5e-5,
                cacheCreation: 6.25e-6, cacheRead: 5e-7,
                fastMultiplier: 2.0),
            "claude-sonnet-4-5": .init(
                input: 3e-6, output: 1.5e-5,
                cacheCreation: 3.75e-6, cacheRead: 3e-7,
                thresholdTokens: 200_000,
                inputAboveThreshold: 6e-6, outputAboveThreshold: 2.25e-5,
                cacheCreationAboveThreshold: 7.5e-6, cacheReadAboveThreshold: 6e-7),
            "claude-sonnet-4-6": .init(
                input: 3e-6, output: 1.5e-5,
                cacheCreation: 3.75e-6, cacheRead: 3e-7),
            "claude-sonnet-4-5-20250929": .init(
                input: 3e-6, output: 1.5e-5,
                cacheCreation: 3.75e-6, cacheRead: 3e-7,
                thresholdTokens: 200_000,
                inputAboveThreshold: 6e-6, outputAboveThreshold: 2.25e-5,
                cacheCreationAboveThreshold: 7.5e-6, cacheReadAboveThreshold: 6e-7),
            "claude-opus-4-20250514": .init(
                input: 1.5e-5, output: 7.5e-5,
                cacheCreation: 1.875e-5, cacheRead: 1.5e-6),
            "claude-opus-4-1": .init(
                input: 1.5e-5, output: 7.5e-5,
                cacheCreation: 1.875e-5, cacheRead: 1.5e-6),
            "claude-sonnet-4-20250514": .init(
                input: 3e-6, output: 1.5e-5,
                cacheCreation: 3.75e-6, cacheRead: 3e-7,
                thresholdTokens: 200_000,
                inputAboveThreshold: 6e-6, outputAboveThreshold: 2.25e-5,
                cacheCreationAboveThreshold: 7.5e-6, cacheReadAboveThreshold: 6e-7)
        ]
    )

    private static let gemini = PricingDataSet.ProviderTable<PricingDataSet.GeminiEntry>(
        displayName: "Google Gemini",
        models: [
            "gemini-2.5-pro": .init(
                input: 1.25e-6, output: 1e-5, cacheRead: 3.1e-7,
                thresholdTokens: 200_000,
                inputAboveThreshold: 2.5e-6, outputAboveThreshold: 1.5e-5,
                cacheReadAboveThreshold: 6.25e-7),
            "gemini-2.5-flash": .init(input: 3e-7,  output: 2.5e-6, cacheRead: 7.5e-8),
            "gemini-2.5-flash-lite": .init(input: 1e-7,  output: 4e-7,  cacheRead: 2.5e-8),
            "gemini-3-pro": .init(
                input: 2e-6, output: 1.2e-5, cacheRead: 5e-7,
                thresholdTokens: 200_000,
                inputAboveThreshold: 4e-6, outputAboveThreshold: 1.8e-5,
                cacheReadAboveThreshold: 1e-6),
            "gemini-3-pro-preview": .init(
                input: 2e-6, output: 1.2e-5, cacheRead: 5e-7,
                thresholdTokens: 200_000,
                inputAboveThreshold: 4e-6, outputAboveThreshold: 1.8e-5,
                cacheReadAboveThreshold: 1e-6),
            "gemini-3-flash": .init(input: 3.5e-7, output: 2.8e-6, cacheRead: 8.75e-8),
            "gemini-3-flash-lite": .init(input: 1.25e-7, output: 5e-7, cacheRead: 3.1e-8)
        ]
    )

    private static let grok = PricingDataSet.ProviderTable<PricingDataSet.GrokEntry>(
        displayName: "xAI Grok",
        models: [
            "grok-build":       .init(input: 1e-6,    output: 2e-6,    cacheRead: nil),
            "grok-build-0.1":   .init(input: 1e-6,    output: 2e-6,    cacheRead: nil),
            "grok-4":           .init(input: 3e-6,    output: 1.5e-5,  cacheRead: 7.5e-7),
            "grok-4-fast":      .init(input: 2e-7,    output: 5e-7,    cacheRead: 5e-8),
            "grok-4.1-fast":    .init(input: 2e-7,    output: 5e-7,    cacheRead: 5e-8),
            "grok-4.7": .init(
                input: 2e-06,
                output: 6e-06,
                cacheRead: 5e-07,
                thresholdTokens: 200000,
                inputAboveThreshold: 4e-06,
                outputAboveThreshold: 1.2e-05,
                cacheReadAboveThreshold: 1e-06
            ),
            "grok-4.3":         .init(input: 1.25e-6, output: 2.5e-6,  cacheRead: 3.1e-7),
            "grok-4.20":        .init(input: 2e-6,    output: 6e-6,    cacheRead: 2e-7),
            "grok-3":           .init(input: 3e-6,    output: 1.5e-5,  cacheRead: 7.5e-7),
            "grok-3-mini":      .init(input: 3e-7,    output: 5e-7,    cacheRead: 7.5e-8),
            "grok-code-fast-1": .init(input: 2e-7,    output: 1.5e-6,  cacheRead: 2e-8)
        ]
    )

    /// Meta Model API rates for Muse Spark (dev.meta.ai pricing, 2026-09):
    /// standard $1.25 / $4.25 per 1M with cached input at $0.15; the
    /// contributor variants — whose content may be used for product
    /// improvement — at $0.10 / $0.20 with cached input at $0.002. No cache
    /// write charge and no long-context premium; reasoning bills as output.
    /// Mistral La Plateforme rates for the models Mistral Vibe runs
    /// (LiteLLM `mistral/…`, 2026-09): `mistral-vibe-cli-latest` is the
    /// Medium 3.5 alias the CLI ships as its default.
    private static let mistral = PricingDataSet.ProviderTable<PricingDataSet.MistralEntry>(
        displayName: "Mistral AI",
        models: [
            "mistral-vibe-cli-latest":     .init(input: 1.5e-6,  output: 7.5e-6, cacheRead: 1.5e-7),
            "mistral-vibe-cli-with-tools": .init(input: 1.5e-6,  output: 7.5e-6, cacheRead: 1.5e-7),
            "mistral-vibe-cli-fast":       .init(input: 1.5e-7,  output: 6e-7,   cacheRead: 1.5e-8),
            "mistral-medium-3.5":          .init(input: 1.5e-6,  output: 7.5e-6, cacheRead: 1.5e-7),
            "devstral-latest":             .init(input: 4e-7,    output: 2e-6,   cacheRead: nil),
            "devstral-small-latest":       .init(input: 1e-7,    output: 3e-7,   cacheRead: nil),
            "codestral-latest":            .init(input: 3e-7,    output: 9e-7,   cacheRead: 3e-8)
        ]
    )

    /// Cognition's SWE model rates as LiteLLM publishes them (`cognition/…`,
    /// 2026-09). Newer SWE models Devin runs price as soon as a source lists
    /// them.
    private static let cognition = PricingDataSet.ProviderTable<PricingDataSet.CognitionEntry>(
        displayName: "Cognition",
        models: [
            "swe-1.6":           .init(input: 5e-7,   output: 2.5e-6,  cacheRead: 2e-7),
            "swe-1.7":           .init(input: 5e-7,   output: 2.5e-6,  cacheRead: 2e-7),
            "swe-1.7-lightning": .init(input: 2.5e-6, output: 1.25e-5, cacheRead: 1e-6)
        ]
    )

    private static let muse = PricingDataSet.ProviderTable<PricingDataSet.MuseEntry>(
        displayName: "Meta AI",
        models: [
            "muse-wonder-1.0": .init(
                input: 4e-06,
                output: 2e-05,
                cacheRead: 2e-07
            ),
            "muse-spark-1.3":             .init(input: 1.25e-6, output: 4.25e-6, cacheRead: 1.5e-7),
            "muse-spark-1.2":             .init(input: 1.25e-6, output: 4.25e-6, cacheRead: 1.5e-7),
            "muse-spark-1.1":             .init(input: 1.25e-6, output: 4.25e-6, cacheRead: 1.5e-7),
            "muse-spark-1.3-contributor": .init(input: 1e-7,    output: 2e-7,    cacheRead: 2e-9),
            "muse-spark-1.2-contributor": .init(input: 1e-7,    output: 2e-7,    cacheRead: 2e-9)
        ]
    )

    private static let antigravity = PricingDataSet.ProviderTable<PricingDataSet.AntigravityEntry>(
        displayName: "Google AntiGravity (shadow rates)",
        models: [
            "antigravity-default": .init(
                input: 3e-6, output: 1.5e-5,
                cacheRead: 3e-7, cacheCreation: 3.75e-6,
                displayLabel: "Sonnet-rate est."),
            "antigravity-claude-sonnet": .init(
                input: 3e-6, output: 1.5e-5,
                cacheRead: 3e-7, cacheCreation: 3.75e-6),
            "antigravity-claude-opus": .init(
                input: 5e-6, output: 2.5e-5,
                cacheRead: 5e-7, cacheCreation: 6.25e-6),
            "antigravity-claude-haiku": .init(
                input: 1e-6, output: 5e-6,
                cacheRead: 1e-7, cacheCreation: 1.25e-6),
            "antigravity-gemini-pro": .init(
                input: 1.25e-6, output: 1e-5,
                cacheRead: 3.1e-7, cacheCreation: 0),
            "antigravity-gemini-flash": .init(
                input: 3e-7, output: 2.5e-6,
                cacheRead: 7.5e-8, cacheCreation: 0)
        ]
    )
}
