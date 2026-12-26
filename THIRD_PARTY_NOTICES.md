# Third-Party Notices

Vibe Bar is licensed under the GNU Affero General Public License v3.0 only.
This document records the upstream projects whose code is adapted by Vibe Bar,
the packages it directly includes, and the projects acknowledged as design or
interoperability references.

## Adapted implementations

### CodexBar

- Project: [steipete/CodexBar](https://github.com/steipete/CodexBar)
- Relationship: Vibe Bar adapts or reimplements selected browser-cookie and
  Keychain utilities, provider behaviors, and AntiGravity local-probe logic
  with reference to CodexBar. Individual source files retain focused
  `Ported from`, `Modeled after`, or equivalent attribution where applicable.
- License: [MIT](Resources/ThirdPartyLicenses/CodexBar.txt)
  ([upstream](https://github.com/steipete/CodexBar/blob/main/LICENSE))
- Copyright: Copyright (c) 2026 Peter Steinberger

The complete copyright and permission notice covering the adapted CodexBar
portions is included in this repository at the local license link above.

## In-house packages

### agent-session-kit

- Project:
  [AstroQore/agent-session-kit](https://github.com/AstroQore/agent-session-kit)
- Relationship: maintained by AstroQore, the same organization that
  maintains Vibe Bar. Extracted from this repository, and developed as a
  standalone public package with its own changelog, semver tags, and
  releases.
- Use in Vibe Bar: local coding-agent session discovery, parsing, the
  full-text session index, session deletion planning, harness naming, and
  the local MCP Unix-socket / stdio transport.
- How it is consumed: pinned to an exact tag in `Package.swift` and linked
  statically into `Vibe Bar.app`'s executable — there is no separate
  framework or dylib in the bundle. The version compiled into a build is
  `AgentSessionKitInfo.version`, shown in Settings › System › Components.
- License: AGPL-3.0-only — the same license as Vibe Bar, so no separate
  notice file is bundled.
- Third-party code: the package vendors the decompression half of
  **Zstandard** v1.5.7 ([facebook/zstd](https://github.com/facebook/zstd),
  `lib/common/` and `lib/decompress/`, no compressor, no legacy formats, no
  assembly) as its `CZstd` target, so a Codex rollout the CLI has compressed
  to `.jsonl.zst` can be read — macOS ships neither a zstd library nor its
  headers. Zstandard is dual-licensed BSD 3-Clause / GPL-2.0; it is used
  under the [BSD 3-Clause License](Resources/ThirdPartyLicenses/Zstandard.txt),
  which is bundled with the app. The package has no other dependencies.

### vibe-bar-i18n

- Project:
  [AstroQore/vibe-bar-i18n](https://github.com/AstroQore/vibe-bar-i18n)
- Use: every user-facing string, in every language the app ships, as a
  Swift package (`VibeBarLocalization`) pinned to an exact tag in
  `Package.swift`. The catalogue is shared with the cross-platform client.
- License: MIT (in-house; a permissive catalogue is a normal dependency of
  a copyleft app, and a translator should not have to reason about copyleft
  to contribute a language).

## Bundled assets

### Lobe Icons

- Project: [lobehub/lobe-icons](https://github.com/lobehub/lobe-icons)
- Use in Vibe Bar: `Resources/ProviderIcons/ProviderIcon-googleai.svg` is
  Google's four-segment G taken from that project's `icons/google.svg`, with
  the viewBox cropped to the mark and the brand colours dropped because the
  renderer tints the shape. `ProviderIcon-metaai.svg` (Meta AI) and
  `ProviderIcon-muse.svg` (Meta's infinity mark, standing in for Muse Code)
  come from its `icons/metaai.svg` and `icons/meta.svg` as published in the
  npm package `@lobehub/icons-static-svg@1.95.0`, drawn the same
  single-colour way with the viewBox padded. The marks themselves remain
  Meta's trademarks.
- The Misc marks for GitHub Copilot, OpenCode Go, Kilo, Kiro, Ollama,
  Z.ai, Kimi, MiniMax, Bailian, Volcengine, Hunyuan, Tencent Cloud, Spark and Baidu,
  and the Skills page's Hermes Agent mark, use monochrome paths from
  `@lobehub/icons-static-svg@1.107.0`. The SVG headers identify the
  individual sources and small-size adaptations.
- License: [MIT](Resources/ThirdPartyLicenses/LobeIcons.txt)
  ([upstream](https://github.com/lobehub/lobe-icons/blob/master/LICENSE))
- Copyright: Copyright (c) 2023 LobeHub

### Simple Icons

- Project: [simple-icons/simple-icons](https://github.com/simple-icons/simple-icons)
- Use in Vibe Bar: `Resources/ProviderIcons/ProviderIcon-xsubscription.svg` is
  the X logo taken from that project's `icons/x.svg` at release 16.35.0, with
  the viewBox padded so the mark sits in the middle 80% like the other icons.
  It names The X Subscription on the SpaceXSI card.
  The OpenRouter, Xiaomi (MiMo), Warp, DeepSeek and Vercel marks use
  simplified paths from the same release, fitted to square viewBoxes.
- License: [CC0 1.0](Resources/ThirdPartyLicenses/SimpleIcons.txt)
  ([upstream](https://github.com/simple-icons/simple-icons/blob/develop/LICENSE.md));
  the marks remain their respective owners' trademarks, per the project's
  [disclaimer](https://github.com/simple-icons/simple-icons/blob/develop/DISCLAIMER.md).

Brand marks in `Resources/ProviderIcons/` remain the trademarks of their
respective owners; Vibe Bar draws them to identify the service a quota belongs
to — in the menu bar, in the app's own surfaces, and, thresholded to 1-bit at
14–16 px, on an e-ink panel the user has configured — and the license above
covers only the copied vector artwork.

The Cognition, Devin, Mistral AI and Mistral Vibe marks are the owners' own
published vector files, reproduced without redrawing: `ProviderIcon-cognition.svg`
from `cognition.com/icon.svg`, `ProviderIcon-devin.svg` from
`devin.ai/favicon.svg`, `ProviderIcon-mistral.svg` from the emblem in Mistral's
`mistralai/platform-docs-public` logo, and `ProviderIcon-mistral-vibe.svg` from
`mistralai/mistral-vibe`'s `distribution/zed/icons/mistral_vibe.svg`. Only the
canvas was squared for the icon renderer; each file names its source.

The Muse mark, `ProviderIcon-museagent.svg`, is Meta's own published logo for
Muse, `muse.ai/images/hatch/muse-logo.svg`: its single path is reproduced
without redrawing, filled in one colour instead of the original blue gradient,
on a canvas squared for the icon renderer. It remains Meta's trademark.

### Fusion Pixel 12px (缝合怪像素字体)

- Project:
  [TakWolf/fusion-pixel-font](https://github.com/TakWolf/fusion-pixel-font)
- Use in Vibe Bar:
  `Sources/VibeBarCore/Resources/Fonts/FusionPixel-12px-Proportional-zh_hans.otf`
  is the preview typeface for e-ink displays. A Dot. Quote/0 render of Latin,
  digit and CJK sample strings was compared pixel-for-pixel against local
  renders, and the device's unsuffixed `text-pixel-12` class matched this face
  exactly — so the in-app preview draws what the panel will draw.
- Redistributed **unmodified**, as released upstream. The bundled file is
  release `2025.08.24` (the 12px, proportional, `zh_hans` variant), pinned
  rather than tracking the newest tag because later releases redraw `1` and `y`
  and the device firmware still carries the older shapes. `EInkFonts` documents
  the re-verification to do before moving the pin.
- License: [OFL 1.1](Resources/ThirdPartyLicenses/FusionPixelFont.txt)
  ([upstream](https://github.com/TakWolf/fusion-pixel-font/blob/master/LICENSE-OFL))
- Copyright: Copyright (c) 2022, TakWolf, with Reserved Font Name "Fusion Pixel".
  The font is itself a fusion of Ark Pixel, Cubic 11 and Galmuri. The upstream
  release ships those projects' own notices next to its `OFL.txt`, as
  `LICENSE/ark-pixel.txt`, `LICENSE/cubic-11.txt` and `LICENSE/galmuri.txt`;
  the bundled license file is upstream's `OFL.txt` verbatim, followed by all
  three of them reproduced verbatim under a "Constituent project notices"
  heading — Ark Pixel (Copyright (c) 2021, TakWolf, Reserved Font Name "Ark
  Pixel", OFL 1.1), Cubic 11 (an unlimited free-software grant, carrying the
  OFL 1.1 notices of its own ancestors JF Dot M+H 12, Copyright (c) 2005 M+
  FONTS PROJECT, and M+ BITMAP FONTS, Copyright (C) 2002-2004 COZ) and Galmuri
  (Copyright (c) 2019–2025 Lee Minseo, OFL 1.1).

### Vibe Bar Paper Sans (subset of ChillDuanSans / 寒蝉端黑体)

- Project:
  [Warren2060/ChillDuanSans](https://github.com/Warren2060/ChillDuanSans) —
  寒蝉端黑体, by ChillType.
- Use in Vibe Bar:
  `Sources/VibeBarCore/Resources/Fonts/VibeBarPaperSans-{Regular,Bold}.otf` are
  the proportional preview faces for e-ink displays, matching the device's
  `text-[Npx]-chillduansans` class.
- **Modified.** Each file is a subset of the upstream OTF restricted to Basic
  Latin, the Latin-1 and General Punctuation characters the presets emit, and
  the arrow / maths signs they may use — about 17 KB each, down from 7 MB. The
  OFL reserves the font name "Duan" for the upstream project and a subset is a
  Modified Version, so the subsets are renamed to the neutral family
  **Vibe Bar Paper Sans**; the upstream copyright and license strings are kept
  intact in the `name` table. CJK text in the preview falls back to the system
  font (the device still draws it in the real typeface).
- License: [OFL 1.1](Resources/ThirdPartyLicenses/ChillDuanSans.txt)
- Copyright: © 2023 ChillType, with Reserved Font Name 'Duan'; © 2022 The
  Figtree Project Authors; © 2014-2021 Adobe, with Reserved Font Name 'Source'.

Vibe Bar deliberately does **not** bundle zpix, the face behind the device's
`text-pixel-12-zpix` class: its commercial license is not compatible with
redistribution. Presets should prefer the unsuffixed `text-pixel-12` class,
which is the Fusion Pixel face above.

## Direct dependencies

### SweetCookieKit 0.5.2

- Project: [steipete/SweetCookieKit](https://github.com/steipete/SweetCookieKit)
- Use in Vibe Bar: local Safari, Chromium, and Firefox cookie access, plus
  exact-field Chromium localStorage reads for browser-backed credentials.
  The same macOS key derivation and CBC helpers from `ChromeCookieImporter.swift`
  are vendored in `ChromiumSafeStorage.swift` for the Electron account-events probe.
- License: [MIT](Resources/ThirdPartyLicenses/SweetCookieKit.txt)
  ([upstream](https://github.com/steipete/SweetCookieKit/blob/v0.5.2/LICENSE))

### Sparkle 2.9.4

- Project: [sparkle-project/Sparkle](https://github.com/sparkle-project/Sparkle)
- Use in Vibe Bar: signed application update discovery and installation.
- License:
  [Sparkle license and external component notices](Resources/ThirdPartyLicenses/Sparkle.txt)
  ([upstream](https://github.com/sparkle-project/Sparkle/blob/2.9.4/LICENSE))

Dependency versions are declared in `Package.swift`. The complete license
texts and bundled-component notices are stored under
`Resources/ThirdPartyLicenses/`. `Scripts/build_app.sh` packages that directory
and this notice in `Vibe Bar.app/Contents/Resources/` so binary distributions
carry the required notices.

## Reference projects not bundled by these relationships

- [CC Switch](https://github.com/farion1231/cc-switch) — reference and
  interoperability target for unified Skills management, and the reference
  for the Usage page's request log and speed metrics. License:
  [MIT](https://github.com/farion1231/cc-switch/blob/main/LICENSE).
- [Magpie](https://github.com/yetone/magpie) — design reference for the
  Workbench's session reader and the Library's resource model. No Magpie
  code is embedded. License:
  [MIT](https://github.com/yetone/magpie/blob/main/LICENSE).
- [CLIProxyAPI](https://github.com/router-for-me/CLIProxyAPI) — ecosystem
  reference for multi-provider CLI account and quota workflows. Vibe Bar does
  not embed, launch, or require CLIProxyAPI. License:
  [MIT](https://github.com/router-for-me/CLIProxyAPI/blob/main/LICENSE).
- [ccusage](https://github.com/ccusage/ccusage) — reference for local token and
  session-cost parsing and pricing semantics. License:
  [MIT](https://github.com/ccusage/ccusage/blob/main/LICENSE).

## Vibe Bar's own sync kernel

`Sources/VibeBarSyncKit`, the sync protocol layer linked into the app, is part
of this project and is licensed under the Apache License 2.0 rather than
AGPL-3.0. Its licence text ships in the app bundle as
`VibeBarSyncKit-LICENSE.txt`.

All project names and trademarks belong to their respective owners. Listing a
project here does not imply affiliation, sponsorship, or endorsement.
