import Foundation

// MARK: - Brand marks: named here, drawn by each client
//
// The kit decides *which* mark a company, SubProvider, harness or pool
// wears. A mark's stable identity is its `BrandMarkID`; the asset it is drawn
// from is an attribute of it (`ProviderCatalog.marks`, `MarkDefinition`), so
// a file can be renamed without changing the mark. The JSON contract carries
// only ids, resource names and file digests.
//
// What follows the ids here — draw-scale overshoot, SF Symbol fallbacks,
// whose accent tints a mark — is the Apple clients' presentation, kept in this
// Swift API for the Mac and the iPhone and out of the JSON contract. The kit
// never draws: no AppKit, no UIKit, no SwiftUI. The Mac's `ProviderBrandIcon`
// resolves `resourceName` against `Resources/ProviderIcons` and renders it.
//
// The rules were moved here unchanged from the Mac's `ProviderBrandIcon.swift`;
// `ProviderMarkSnapshotTests` pins every answer to what that file returned.

/// A brand the `ToolType` axis cannot name.
///
/// That axis is L2 — the thing whose quota is being read. Two kinds of brand
/// sit off it. An **L1 company** above a pair of tools: SpaceXAI over Grok and
/// Cursor, Google AI over Gemini and AntiGravity. And an **L2 SubProvider that
/// shares another tool's account**: Grok Bot's quota arrives inside Cursor's,
/// so the tool axis says Cursor and only the bucket says otherwise.
///
/// Drawing those from a member is how the SpaceXAI tab wore Grok's slash, the
/// Google AI tab wore Gemini's spark, and Grok Bot wore Cursor's cursor.
public enum BrandMark: String, CaseIterable, Hashable, Sendable {
    case spaceXAI
    case googleAI
    case anthropic
    case metaAI
    case cognition
    case mistralAI
    case grokBot
    /// The X Subscription — SpaceXAI's bundle of Grok, Grok Bot, Cursor and
    /// X Premium. Worn by the family card's plan row when an account is on
    /// it, where the product row used to read "Grok".
    case xSubscription
    /// The Codex **harness** — CLI, exec, the desktop app's Codex tab. On the
    /// quota axis the same adapter's SubProvider is ChatGPT Agentic, which
    /// keeps ChatGPT's mark (`ProviderIcon-codex`); only a usage row or a
    /// session, which names the harness, wears this.
    case codex

    /// The L1 company mark for a provider, where the company has one the
    /// representative tool does not already wear. OpenAI is absent on
    /// purpose: `ProviderIcon-codex` *is* ChatGPT's mark, which is how OpenAI
    /// signs everything Vibe Bar meters. Anthropic is not Claude — the company
    /// has a mark of its own, and the Claude mark on the Anthropic tab was
    /// a product standing in for its maker. Read from `ProviderCatalog`.
    public static func company(for tool: ToolType) -> BrandMark? {
        ProviderCatalog.quotaIdentity(tool: tool, bucketID: nil)?.company.brandMark
    }

    /// The mark an L2 SubProvider wears when it is not its tool's own, keyed
    /// by the bucket — the same seam `quotaSubProviderName(bucketID:)` names
    /// it by, so the icon and the label can never disagree. Read from
    /// `ProviderCatalog`.
    public static func subProvider(tool: ToolType, bucketID: String?) -> BrandMark? {
        ProviderCatalog.quotaIdentity(tool: tool, bucketID: bucketID)?.subProvider.brandMark
    }

    /// The mark's stable identity in the catalogue and the JSON contract.
    public var id: BrandMarkID {
        switch self {
        case .spaceXAI:  return .spaceXAI
        case .googleAI:  return .googleAI
        case .anthropic: return .anthropic
        case .metaAI:    return .metaAI
        case .cognition: return .cognition
        case .mistralAI: return .mistralAI
        case .grokBot:   return .grokBot
        case .xSubscription: return .xSubscription
        case .codex:     return .codex
        }
    }

    /// The asset name, without extension: `ProviderIcons/<name>.svg` on the
    /// Mac. An attribute of `id`, read from `ProviderCatalog.marks`.
    public var resourceName: String {
        guard let definition = ProviderCatalog.mark(id) else {
            preconditionFailure("\(id.rawValue) has no MarkDefinition")
        }
        return definition.resourceName
    }

    /// Apple clients only. The same overshoot every dedicated tool mark uses,
    /// for the same reason.
    ///
    /// These arrived fitted edge-to-edge in their own viewBox, so this was 1
    /// for a while — and at 1 the source's canvas boundary lands exactly on the
    /// visible edge and draws a faint frame around the glyph. The tool marks
    /// never show it because they are authored with a tenth of the canvas as
    /// margin on each side, which is precisely what 1.25 crops away. Their
    /// viewBoxes now carry that same margin, so they overshoot too.
    public var drawScale: Double { 1.25 }

    /// Apple clients only: the SF Symbol drawn when the asset is missing.
    public var fallbackSymbol: String {
        switch self {
        case .spaceXAI:  return "x.circle"
        case .googleAI:  return "g.circle"
        case .anthropic: return "a.circle"
        case .metaAI:    return "m.circle"
        case .cognition: return "hexagon"
        case .mistralAI: return "square.grid.3x3"
        case .grokBot:   return "circle.dashed"
        case .xSubscription: return "xmark"
        case .codex:     return "terminal"
        }
    }

    /// Apple clients only: whose palette entry tints this mark when a surface
    /// asks for colour.
    ///
    /// The marks have no accents of their own — provider accents are keyed by
    /// `ToolType` — so each borrows the one its company already owns. Grok Bot
    /// is xAI's app, so it takes xAI's.
    public var accentTool: ToolType {
        switch self {
        case .spaceXAI, .grokBot, .xSubscription: return .grok
        case .googleAI:           return .gemini
        case .anthropic:          return .claude
        case .metaAI:             return .muse
        case .cognition:          return .devin
        case .mistralAI:          return .mistralVibe
        case .codex:              return .codex
        }
    }
}

extension ToolType {
    /// The id of this tool's own mark, or `nil` for `.noQuotaHarness`, which
    /// is not a provider and has no mark (its rows draw their harness's own).
    /// Two tools can share one mark: ChatGPT Chat and Codex both wear
    /// ChatGPT's, the two Bailian, Hunyuan and Doubao plans their
    /// SubProvider's.
    public var markID: BrandMarkID? {
        switch self {
        case .codex, .chatgptChat: return .chatGPT
        case .claude:      return .claude
        case .alibaba, .alibabaTokenPlan: return .bailian
        case .gemini:      return .geminiWeb
        case .antigravity: return .antigravity
        case .grok:        return .grok
        case .copilot:     return .githubCopilot
        case .zai:         return .zhipu
        case .minimax:     return .minimax
        case .kimi:        return .kimi
        case .cursor:      return .cursor
        case .muse:        return .museCode
        case .museAgent:   return .museAgent
        case .devin:       return .devin
        case .mistralVibe: return .mistralVibe
        case .mimo:        return .mimo
        case .iflytek:     return .iflytek
        case .tencentHunyuan, .tencentTokenPlan: return .hunyuan
        case .volcengine, .volcengineAgentPlan: return .doubao
        case .baiduQianfan: return .qianfan
        case .vercelTokenPass: return .vercel
        case .openCodeGo:  return .openCodeGo
        case .kilo:        return .kilo
        case .kiro:        return .kiro
        case .ollama:      return .ollama
        case .openRouter:  return .openRouter
        case .warp:        return .warp
        case .deepSeek:    return .deepSeek
        case .noQuotaHarness: return nil
        }
    }

    /// The asset name of this tool's own mark, without extension — an
    /// attribute of `markID`, read from `ProviderCatalog.marks` — or `nil`
    /// for `.noQuotaHarness`.
    public var markResourceName: String? {
        markID.flatMap(ProviderCatalog.mark)?.resourceName
    }

    /// Apple clients only: how far past its canvas the mark is drawn, as a
    /// multiple of the canvas.
    ///
    /// All dedicated and linked tools render at the same overshoot. A 1.0 for
    /// Codex and Claude once let the paths reach the canvas edge, and the
    /// anti-aliased boundary read as a thin halo around the glyph while the
    /// 1.25 brands overshot and got clipped to crisp edges. Same scale, same
    /// edge treatment. The misc marks were authored with a wider margin.
    public var markDrawScale: Double {
        switch self {
        case .codex, .chatgptChat, .claude, .gemini, .antigravity, .grok, .copilot, .cursor, .muse, .museAgent, .devin, .mistralVibe:
            return 1.25
        case .alibaba, .alibabaTokenPlan, .minimax, .kimi, .mimo, .iflytek, .tencentHunyuan, .tencentTokenPlan, .volcengine, .volcengineAgentPlan, .baiduQianfan, .openCodeGo, .kilo, .kiro, .ollama, .openRouter, .deepSeek, .warp, .noQuotaHarness:
            return 1.36
        case .vercelTokenPass:
            return 1.0
        case .zai:
            return 1.5
        }
    }

    /// Apple clients only: the SF Symbol drawn when this tool's asset is
    /// missing — picked for
    /// variety and a hint of the provider's identity.
    public var markFallbackSymbol: String {
        switch self {
        case .codex, .chatgptChat: return "sparkle.magnifyingglass"
        case .claude:      return "sparkles"
        case .alibaba:     return "cube.transparent"
        case .alibabaTokenPlan: return "creditcard"
        case .gemini:      return "sparkle"
        case .antigravity: return "arrow.up.forward.app"
        case .grok:        return "x.circle"
        case .copilot:     return "chevron.left.forward.slash.chevron.right"
        case .zai:         return "z.circle"
        case .minimax:     return "function"
        case .kimi:        return "moon.stars"
        case .cursor:      return "cursorarrow.rays"
        case .muse:        return "infinity"
        case .museAgent:   return "m.circle"
        case .devin:       return "hexagon"
        case .mistralVibe: return "square.grid.3x3"
        case .mimo:        return "m.square.fill"
        case .iflytek:     return "waveform"
        case .tencentHunyuan:   return "globe.asia.australia"
        case .tencentTokenPlan: return "creditcard.circle"
        case .volcengine:  return "flame.fill"
        case .volcengineAgentPlan: return "flame.circle.fill"
        case .baiduQianfan: return "pawprint.fill"
        case .vercelTokenPass: return "triangle.fill"
        case .openCodeGo:  return "terminal"
        case .kilo:        return "k.circle.fill"
        case .kiro:        return "command"
        case .ollama:      return "cloud"
        case .openRouter:  return "point.3.connected.trianglepath.dotted"
        case .deepSeek:    return "fish"
        case .warp:        return "terminal.fill"
        case .noQuotaHarness: return "terminal"
        }
    }
}

/// What an Apple client draws for one subject: a tool's own mark, a
/// `BrandMark` no tool owns, or an SF Symbol placeholder where this build has
/// no art. Other platforms read `markID` from the JSON contract instead.
public enum ProviderMark: Hashable, Sendable {
    /// The tool's own mark (`ToolType.markResourceName`), tinted with the
    /// tool's own accent.
    case tool(ToolType)
    /// A mark no tool owns (`BrandMark.resourceName`), tinted with
    /// `BrandMark.accentTool`'s accent.
    case brand(BrandMark)
    /// No art: an SF Symbol name.
    case symbol(String)

    /// The mark's stable id, or `nil` for a placeholder (and for
    /// `.tool(.noQuotaHarness)`, which has no mark).
    public var markID: BrandMarkID? {
        switch self {
        case .tool(let tool):   return tool.markID
        case .brand(let mark):  return mark.id
        case .symbol:           return nil
        }
    }

    /// The asset name without extension, or `nil` for a placeholder (and for
    /// `.tool(.noQuotaHarness)`, which has no mark).
    public var resourceName: String? {
        switch self {
        case .tool(let tool):   return tool.markResourceName
        case .brand(let mark):  return mark.resourceName
        case .symbol:           return nil
        }
    }

    /// Overshoot past the canvas; 1 for a placeholder.
    public var drawScale: Double {
        switch self {
        case .tool(let tool):   return tool.markDrawScale
        case .brand(let mark):  return mark.drawScale
        case .symbol:           return 1
        }
    }

    /// The SF Symbol drawn when the asset is missing (or always, for a
    /// placeholder).
    public var fallbackSymbol: String {
        switch self {
        case .tool(let tool):   return tool.markFallbackSymbol
        case .brand(let mark):  return mark.fallbackSymbol
        case .symbol(let name): return name
        }
    }

    /// Whose provider accent tints the mark, or `nil` for a placeholder, whose
    /// colour is the client's own rule (the Mac's `Theme.harnessAccent`).
    public var accentTool: ToolType? {
        switch self {
        case .tool(let tool):   return tool
        case .brand(let mark):  return mark.accentTool
        case .symbol:           return nil
        }
    }
}
