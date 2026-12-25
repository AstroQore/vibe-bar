import Foundation

/// Codable shape of the bundled / fetched `pricing.json`.
///
/// The schema version gates "is this file safe to load with this
/// build of the app"? When the loader sees a newer version it falls
/// back to the bundled copy (or the in-code fallback when the bundle
/// resource is missing — e.g. inside a test target).
///
/// Every per-model entry uses a separate struct because the provider
/// pricing shapes diverge (tiered Gemini / Claude rates, Anthropic
/// cache-creation rate, Grok / Codex flat-rate). Single-rate code
/// would either lose fidelity or force every model to model the union
/// of every other provider's quirks.
public struct PricingDataSet: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 2
    /// Hard cap on a cached / bundled `PricingDataSet` so a corrupt
    /// file can't blow up the loader. The multi-source cache is filtered to
    /// the provider families Vibe Bar scans; 2 MB leaves headroom for catalog
    /// growth. Raw downloads are capped separately by each refresher.
    public static let maxBytes = 2 * 1024 * 1024

    public let schemaVersion: Int
    public let updatedAt: String
    public let calculationVersion: Int
    public let providers: Providers

    public init(
        schemaVersion: Int,
        updatedAt: String,
        calculationVersion: Int,
        providers: Providers
    ) {
        self.schemaVersion = schemaVersion
        self.updatedAt = updatedAt
        self.calculationVersion = calculationVersion
        self.providers = providers
    }

    /// The families added after caches were already on disk (`muse`,
    /// `mistral`, `cognition`) take `floor`'s table when this one has none.
    func fillingEmptyAddedFamilies(from floor: PricingDataSet) -> PricingDataSet {
        let current = providers
        guard current.muse.models.isEmpty || current.mistral.models.isEmpty || current.cognition.models.isEmpty
        else { return self }
        return PricingDataSet(
            schemaVersion: schemaVersion,
            updatedAt: updatedAt,
            calculationVersion: calculationVersion,
            providers: Providers(
                codex: current.codex,
                claude: current.claude,
                gemini: current.gemini,
                grok: current.grok,
                antigravity: current.antigravity,
                muse: current.muse.models.isEmpty ? floor.providers.muse : current.muse,
                mistral: current.mistral.models.isEmpty ? floor.providers.mistral : current.mistral,
                cognition: current.cognition.models.isEmpty ? floor.providers.cognition : current.cognition
            )
        )
    }

    public struct Providers: Codable, Sendable, Equatable {
        public let codex: ProviderTable<CodexEntry>
        public let claude: ProviderTable<ClaudeEntry>
        public let gemini: ProviderTable<GeminiEntry>
        public let grok: ProviderTable<GrokEntry>
        public let antigravity: ProviderTable<AntigravityEntry>
        public let muse: ProviderTable<MuseEntry>
        public let mistral: ProviderTable<MistralEntry>
        public let cognition: ProviderTable<CognitionEntry>

        public init(
            codex: ProviderTable<CodexEntry>,
            claude: ProviderTable<ClaudeEntry>,
            gemini: ProviderTable<GeminiEntry>,
            grok: ProviderTable<GrokEntry>,
            antigravity: ProviderTable<AntigravityEntry>,
            muse: ProviderTable<MuseEntry> = .init(displayName: "Meta AI", models: [:]),
            mistral: ProviderTable<MistralEntry> = .init(displayName: "Mistral AI", models: [:]),
            cognition: ProviderTable<CognitionEntry> = .init(displayName: "Cognition", models: [:])
        ) {
            self.codex = codex
            self.claude = claude
            self.gemini = gemini
            self.grok = grok
            self.antigravity = antigravity
            self.muse = muse
            self.mistral = mistral
            self.cognition = cognition
        }

        private enum CodingKeys: String, CodingKey {
            case codex, claude, gemini, grok, antigravity, muse, mistral, cognition
        }

        /// `muse`, `mistral` and `cognition` arrived after caches and remote tables were already on disk
        /// without it. A missing table is an empty one rather than a decoding
        /// failure — which would otherwise throw every cached source away and
        /// rebuild the pricing cache from the bundled table alone.
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            codex = try c.decode(ProviderTable<CodexEntry>.self, forKey: .codex)
            claude = try c.decode(ProviderTable<ClaudeEntry>.self, forKey: .claude)
            gemini = try c.decode(ProviderTable<GeminiEntry>.self, forKey: .gemini)
            grok = try c.decode(ProviderTable<GrokEntry>.self, forKey: .grok)
            antigravity = try c.decode(ProviderTable<AntigravityEntry>.self, forKey: .antigravity)
            muse = try c.decodeIfPresent(ProviderTable<MuseEntry>.self, forKey: .muse)
                ?? .init(displayName: "Meta AI", models: [:])
            mistral = try c.decodeIfPresent(ProviderTable<MistralEntry>.self, forKey: .mistral)
                ?? .init(displayName: "Mistral AI", models: [:])
            cognition = try c.decodeIfPresent(ProviderTable<CognitionEntry>.self, forKey: .cognition)
                ?? .init(displayName: "Cognition", models: [:])
        }
    }

    public struct ProviderTable<Entry: Codable & Sendable & Equatable>: Codable, Sendable, Equatable {
        public let displayName: String?
        public let models: [String: Entry]

        public init(displayName: String? = nil, models: [String: Entry]) {
            self.displayName = displayName
            self.models = models
        }
    }

    public struct CodexEntry: Codable, Sendable, Equatable {
        public let input: Double
        public let output: Double
        public let cacheRead: Double?
        public let cacheCreation: Double?
        public let thresholdTokens: Int?
        public let inputAboveThreshold: Double?
        public let outputAboveThreshold: Double?
        public let cacheReadAboveThreshold: Double?
        public let cacheCreationAboveThreshold: Double?
        /// Multiplier applied to the whole cost when the request ran on
        /// the "fast"/"priority" Codex costing tier. `nil` retains the
        /// legacy no-premium behavior (×1).
        public let fastMultiplier: Double?
        /// API-equivalent rates for `service_tier = "ultrafast"`. These
        /// are independent of subscription quota multipliers.
        public let ultrafast: CodexRates?
        public let displayLabel: String?

        public init(
            input: Double,
            output: Double,
            cacheRead: Double?,
            cacheCreation: Double? = nil,
            thresholdTokens: Int? = nil,
            inputAboveThreshold: Double? = nil,
            outputAboveThreshold: Double? = nil,
            cacheReadAboveThreshold: Double? = nil,
            cacheCreationAboveThreshold: Double? = nil,
            fastMultiplier: Double? = nil,
            ultrafast: CodexRates? = nil,
            displayLabel: String? = nil
        ) {
            self.input = input
            self.output = output
            self.cacheRead = cacheRead
            self.cacheCreation = cacheCreation
            self.thresholdTokens = thresholdTokens
            self.inputAboveThreshold = inputAboveThreshold
            self.outputAboveThreshold = outputAboveThreshold
            self.cacheReadAboveThreshold = cacheReadAboveThreshold
            self.cacheCreationAboveThreshold = cacheCreationAboveThreshold
            self.fastMultiplier = fastMultiplier
            self.ultrafast = ultrafast
            self.displayLabel = displayLabel
        }
    }

    public struct CodexRates: Codable, Sendable, Equatable {
        public let input: Double
        public let output: Double
        public let cacheRead: Double?
        public let cacheCreation: Double?
        public let thresholdTokens: Int?
        public let inputAboveThreshold: Double?
        public let outputAboveThreshold: Double?
        public let cacheReadAboveThreshold: Double?
        public let cacheCreationAboveThreshold: Double?

        public init(input: Double, output: Double, cacheRead: Double? = nil,
                    cacheCreation: Double? = nil, thresholdTokens: Int? = nil,
                    inputAboveThreshold: Double? = nil, outputAboveThreshold: Double? = nil,
                    cacheReadAboveThreshold: Double? = nil, cacheCreationAboveThreshold: Double? = nil) {
            self.input = input; self.output = output; self.cacheRead = cacheRead
            self.cacheCreation = cacheCreation; self.thresholdTokens = thresholdTokens
            self.inputAboveThreshold = inputAboveThreshold; self.outputAboveThreshold = outputAboveThreshold
            self.cacheReadAboveThreshold = cacheReadAboveThreshold
            self.cacheCreationAboveThreshold = cacheCreationAboveThreshold
        }
    }

    public struct ClaudeEntry: Codable, Sendable, Equatable {
        public let input: Double
        public let output: Double
        public let cacheCreation: Double
        public let cacheRead: Double
        public let thresholdTokens: Int?
        public let inputAboveThreshold: Double?
        public let outputAboveThreshold: Double?
        public let cacheCreationAboveThreshold: Double?
        public let cacheReadAboveThreshold: Double?
        /// Multiplier applied to the whole cost when the assistant
        /// message was billed on the "fast"/"priority" tier
        /// (`message.usage.speed == "fast"`). `nil` means no premium (×1).
        public let fastMultiplier: Double?

        public init(
            input: Double, output: Double,
            cacheCreation: Double, cacheRead: Double,
            thresholdTokens: Int? = nil,
            inputAboveThreshold: Double? = nil,
            outputAboveThreshold: Double? = nil,
            cacheCreationAboveThreshold: Double? = nil,
            cacheReadAboveThreshold: Double? = nil,
            fastMultiplier: Double? = nil
        ) {
            self.input = input
            self.output = output
            self.cacheCreation = cacheCreation
            self.cacheRead = cacheRead
            self.thresholdTokens = thresholdTokens
            self.inputAboveThreshold = inputAboveThreshold
            self.outputAboveThreshold = outputAboveThreshold
            self.cacheCreationAboveThreshold = cacheCreationAboveThreshold
            self.cacheReadAboveThreshold = cacheReadAboveThreshold
            self.fastMultiplier = fastMultiplier
        }
    }

    public struct GeminiEntry: Codable, Sendable, Equatable {
        public let input: Double
        public let output: Double
        public let cacheRead: Double?
        public let thresholdTokens: Int?
        public let inputAboveThreshold: Double?
        public let outputAboveThreshold: Double?
        public let cacheReadAboveThreshold: Double?
        public let displayLabel: String?

        public init(
            input: Double, output: Double, cacheRead: Double?,
            thresholdTokens: Int? = nil,
            inputAboveThreshold: Double? = nil,
            outputAboveThreshold: Double? = nil,
            cacheReadAboveThreshold: Double? = nil,
            displayLabel: String? = nil
        ) {
            self.input = input
            self.output = output
            self.cacheRead = cacheRead
            self.thresholdTokens = thresholdTokens
            self.inputAboveThreshold = inputAboveThreshold
            self.outputAboveThreshold = outputAboveThreshold
            self.cacheReadAboveThreshold = cacheReadAboveThreshold
            self.displayLabel = displayLabel
        }
    }

    public struct GrokEntry: Codable, Sendable, Equatable {
        public let input: Double
        public let output: Double
        public let cacheRead: Double?
        public let thresholdTokens: Int?
        public let inputAboveThreshold: Double?
        public let outputAboveThreshold: Double?
        public let cacheReadAboveThreshold: Double?
        public let displayLabel: String?

        public init(
            input: Double,
            output: Double,
            cacheRead: Double?,
            thresholdTokens: Int? = nil,
            inputAboveThreshold: Double? = nil,
            outputAboveThreshold: Double? = nil,
            cacheReadAboveThreshold: Double? = nil,
            displayLabel: String? = nil
        ) {
            self.input = input
            self.output = output
            self.cacheRead = cacheRead
            self.thresholdTokens = thresholdTokens
            self.inputAboveThreshold = inputAboveThreshold
            self.outputAboveThreshold = outputAboveThreshold
            self.cacheReadAboveThreshold = cacheReadAboveThreshold
            self.displayLabel = displayLabel
        }
    }

    /// Meta's Muse Spark rates have exactly Grok's shape: input, output and
    /// a cached-input rate, no cache-write charge, no fast tier, and no long-
    /// context premium today (the threshold fields stay available should one
    /// appear).
    public typealias MuseEntry = GrokEntry

    /// Mistral's API rates (what Mistral Vibe's models cost on La Plateforme)
    /// share the same shape: input, output and a cached-input rate.
    public typealias MistralEntry = GrokEntry

    /// Cognition's SWE model rates (what Devin runs) share the same shape.
    public typealias CognitionEntry = GrokEntry

    public struct AntigravityEntry: Codable, Sendable, Equatable {
        public let input: Double
        public let output: Double
        public let cacheRead: Double
        public let cacheCreation: Double
        public let displayLabel: String?

        public init(
            input: Double, output: Double,
            cacheRead: Double, cacheCreation: Double,
            displayLabel: String? = nil
        ) {
            self.input = input
            self.output = output
            self.cacheRead = cacheRead
            self.cacheCreation = cacheCreation
            self.displayLabel = displayLabel
        }
    }
}

extension PricingDataSet {
    public static func empty(updatedAt: String, calculationVersion: Int) -> PricingDataSet {
        PricingDataSet(
            schemaVersion: currentSchemaVersion,
            updatedAt: updatedAt,
            calculationVersion: calculationVersion,
            providers: Providers(
                codex: .init(displayName: "OpenAI", models: [:]),
                claude: .init(displayName: "Anthropic", models: [:]),
                gemini: .init(displayName: "Google AI", models: [:]),
                grok: .init(displayName: ToolType.grok.vendorName, models: [:]),
                antigravity: .init(displayName: "Google AI", models: [:]),
                muse: .init(displayName: "Meta AI", models: [:]),
                mistral: .init(displayName: "Mistral AI", models: [:]),
                cognition: .init(displayName: "Cognition", models: [:])
            )
        )
    }

    public var modelCount: Int {
        providers.codex.models.count
            + providers.claude.models.count
            + providers.gemini.models.count
            + providers.grok.models.count
            + providers.antigravity.models.count
            + providers.muse.models.count
            + providers.mistral.models.count
            + providers.cognition.models.count
    }
}
