# AGENTS.md — Vibe Bar Project Guide for AI Agents

This file is the single source of truth for AI coding agents (Claude Code,
Codex, Cursor, Aider, etc.) working on Vibe Bar. It is **self-contained**:
an agent with no prior knowledge of this project should be able to read
it top-to-bottom and end with a working build and a clean PR.

Humans are welcome here too. The shorter, human-focused version is
[CONTRIBUTING.md](CONTRIBUTING.md).

## Document Map

| File | Audience | Purpose |
| --- | --- | --- |
| [AGENTS.md](AGENTS.md) (this file) | AI agents (and curious humans) | Comprehensive operating manual: orientation, build, conventions, home-directory rule, PR, release. |
| [AGENT-DEPLOY.md](AGENT-DEPLOY.md) | AI agents | Focused "clone → build → smoke-test → optional install" walkthrough. |
| [AGENT-PR.md](AGENT-PR.md) | AI agents | Focused "branch → verify → push → open PR" walkthrough. |
| [docs/DESIGN.md](docs/DESIGN.md) | Anyone touching UI | The visual language: the one flat card recipe, density profiles, where the tokens live, and the two Liquid Glass exceptions (the mini window, the Layout Studio's chrome), and the paper surfaces the e-ink preview draws. |
| [docs/device-sync-official-relay.md](docs/device-sync-official-relay.md) | Anyone touching device sync setup | Creating a group on the Vibe Bar relay: sign-in, regions, bootstrap retries, suspension, and what reaches the control plane. |
| [RELEASING.md](RELEASING.md) | Maintainers | Tag → verified asset → draft GitHub Release, with optional Developer ID notarization. |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Humans | Short version of this file's project rules. |
| [SECURITY.md](SECURITY.md) | Anyone | Security disclosure policy and what not to paste in reports. |
| [README.md](README.md) / [README.ja.md](README.ja.md) / [README.zh-TW.md](README.zh-TW.md) / [README.zh-CN.md](README.zh-CN.md) | End users | What Vibe Bar is and how to install it. |
| [CLAUDE.md](CLAUDE.md) | Claude Code | Auto-loaded entry point that points back to this file. |

If this file ever conflicts with `CONTRIBUTING.md`, the human-facing doc
wins and this file should be updated to match.

## 1. What Vibe Bar Is

Vibe Bar is a native macOS menu-bar app for developers who use OpenAI/Codex
and Anthropic/Claude Code (often side-by-side) and want subscription
quota, usage pace, local token cost, and provider service status visible
in one quiet desktop surface — without opening multiple dashboards.

It is a pure Swift package with source-first distribution and an optional
tag-driven GitHub Release workflow. There is no Xcode workspace, installer,
or production server. The "deploy" target is the user's own Mac (and
optionally `/Applications`); the "publish" target is GitHub.

Key product surfaces:

- Menu-bar quota indicators for OpenAI/Codex and Anthropic/Claude Code.
- Overview dashboard (quota pace, status, cost history, token totals).
- Provider detail pages (utilization, model rankings, heatmaps, hourly
  burn rate, live service status).
- Mini floating window with regular and compact layouts.
- Local-first cost tracking from CLI session logs.
- Privacy controls for retention, clearing derived cost data, and
  disabling cost-history persistence.

## 2. Repository Layout

Single SwiftPM package, four products, one internal library and one test target:

```text
.
├── Package.swift                  # SwiftPM manifest, macOS 26 + Swift 6.2
├── Sources/
│   ├── VibeBarHook/               # Standalone desktop stop receiver
│   ├── VibeBarLocalKit/           # Shared local inbox and SQLite utilities
│   ├── VibeBarSyncKit/            # Device sync protocol, store and engine, shared with the iPhone client (macOS + iOS)
│   ├── VibeBarApp/                # AppKit/SwiftUI menu-bar UI (executable)
│   │   ├── AppDelegate.swift
│   │   ├── AppEnvironment.swift
│   │   ├── AppUpdateController.swift
│   │   ├── StatusItemController.swift
│   │   ├── MiniQuotaWindowController.swift
│   │   ├── ServiceStatusController.swift
│   │   ├── ClaudeWebLoginController.swift
│   │   ├── ClaudeRoutineBudgetWebViewFetcher.swift
│   │   ├── LoginItemController.swift
│   │   ├── MCPController.swift    # Local MCP server's data source (see § 5.1)
│   │   ├── ProviderBrandIcon.swift
│   │   ├── VibeBarApp.swift
│   │   ├── Controllers/           # SwiftUI host controllers
│   │   └── Views/                 # SwiftUI view tree
│   └── VibeBarCore/               # Pure-Swift testable library
│       ├── Adapters/              # Provider quota + response parsers
│       ├── CompanionSkills/       # vibe-bar + vibe-bar-memory skills the app installs (§ 7)
│       ├── Compat/                # agent-session-kit re-export + host defaults
│       ├── Credentials/           # CLI credential readers + Keychain store
│       ├── Display/               # Source switches and what is drawn (§ 7.1)
│       ├── MCP/                   # MCP dispatch, tools, DTOs (see § 5.1)
│       ├── Models/                # Plain data types (settings, quotas, cost)
│       ├── Services/              # Cost scanner, quota refresh, status fetch
│       ├── Storage/               # Local-store roots, caches, settings
│       ├── Localization/          # Re-export of the pinned string package (§ 7.2)
│       ├── Resources/             # pricing.json
│       │   └── Fonts/             # E-ink preview faces (§ 7, THIRD_PARTY_NOTICES.md)
│       ├── Utilities/             # Privacy helpers, formatters, canvas encoder
│       └── Vendored/
├── Tests/
│   └── VibeBarCoreTests/          # `swift test` target
├── Resources/
│   ├── Info.plist                 # Bundle ID, version, LSUIElement, CFBundleLocalizations
│   ├── VibeBar.entitlements       # Empty plist — vibe-bar runs unsandboxed (see § 6)
│   ├── ThirdPartyLicenses/        # Verbatim licenses for bundled art and fonts
│   ├── AppIcon.icon               # Layered Icon Composer app icon, compiled by actool (docs/DESIGN.md § 7.1)
│   └── AppIcon.icns / AppIcon.png # Flat fallback + README image, rendered from AppIcon.icon
├── Scripts/
│   ├── build_app.sh               # App packaging, app icon compile + nested codesign
│   ├── render_app_icon.sh         # Re-renders AppIcon.icns / AppIcon.png from AppIcon.icon
│   ├── release_app.sh             # ZIP, checksum, signed Sparkle appcast
│   ├── lint_localization.py       # Fails on a hardcoded string in a migrated file
│   ├── generate_quota_naming_contract.py # Regenerates docs/contracts/quota-naming-v1.json
│   ├── demo_home.py               # Builds the demo home README screenshots run on (§ 6.5)
│   ├── capture_demo_screenshots.sh# Captures every README surface from demo mode (§ 6.5)
│   └── optimize_screenshots.py    # Palette-quantises the captures (optional, Pillow)
├── design/                        # Design sources: app-icon studies (Cadence chosen), interface icon library
├── docs/
│   ├── DESIGN.md
│   ├── screenshots/               # README images; regenerated, never hand-edited (§ 6.5)
│   └── agent-setup/               # One-line MCP setup an agent runs on itself
│       └── prompt.md              # Addressed to the agent, not to a human
├── .github/
│   ├── ISSUE_TEMPLATE/
│   └── pull_request_template.md
├── AGENTS.md / AGENT-DEPLOY.md / AGENT-PR.md
├── CONTRIBUTING.md / SECURITY.md
├── README.md / README.ja.md / README.zh-TW.md / README.zh-CN.md
├── LICENSE                        # AGPL-3.0-only (Sources/VibeBarSyncKit/LICENSE: Apache-2.0)
└── CLAUDE.md
```

Targets:

- **`VibeBar`** — executable, built from `Sources/VibeBarApp`. The actual
  app binary that goes inside `.build/Vibe Bar.app/Contents/MacOS/VibeBar`.
- **`VibeBarHook`** — standalone signed executable in `Contents/MacOS/`.
  It handles `--cursor-hook` without loading AppKit, Sparkle or session adapters.
- **`VibeBarLocalKit`** — internal library shared by the receiver and Core
  for the inbox, SQLite access and privacy-preserving identifiers.
- **`VibeBarCore`** — library, built from `Sources/VibeBarCore`.
  Testable, pure Swift, no AppKit/SwiftUI imports.
- **`VibeBarSyncKit`** — library, built from `Sources/VibeBarSyncKit`.
  The device sync v2 protocol, store and engine, also consumed by the
  iPhone client (`AstroQore/vibe-bar-ios`), so it is the one target that
  builds for iOS. It also owns the quota bucket model and the pace
  forecast a quota bar draws (`Quota/`: `QuotaBucket`, `QuotaPaceForecast`,
  `QuotaForecastBarProjection`, `FillTimelinePoint`,
  `SubscriptionWindowSample`, `QuotaActivityContext`, the
  `quota-forecast` lane codec), so a phone computes the Mac's forecast with
  the Mac's code. Foundation, CryptoKit, SQLite, zlib and
  `VibeBarLocalization` only: no AppKit, no home-directory or Keychain
  access, no dependency on `VibeBarCore`.
  The host supplies the store directory, the key backend, the system
  events and the "disabled" switch. `VibeBarCore` re-exports it
  (`Compat/VibeBarSyncKitReexport.swift`) and extends it through
  `package` access. Its `public` declarations are another repository's
  API: renaming or removing one is a change to coordinate with that
  client.
- **`VibeBarCoreTests`** — `swift test` target.

Boundary rule: heavy logic lives in `VibeBarCore`; UI glue lives in
`VibeBarApp`. If you find yourself adding parsers, scanners, or storage
to `VibeBarApp`, that's a sign it should move down to Core.

### 2.1 What lives in agent-session-kit instead

Everything that reads a coding agent's **session store** was extracted
into [`agent-session-kit`](https://github.com/AstroQore/agent-session-kit)
and is a package dependency now:

- session discovery, parsing and the per-harness adapters (what used to
  be `Sources/VibeBarCore/Sessions/`),
- the FTS5 session index (`SessionIndexStore`, `SessionIndexService`),
- deletion planning (`SessionDeleter`) and `LiveSQLiteReader`,
- `Harness` / `HarnessCatalog` — the *usage* axis naming only,
- the MCP transports (`MCPSocketServer`, `MCPStdioBridge`) and the
  JSON-RPC primitives (`MCPJSON`, `MCPTool`, `MCPArguments`, …),
- `RealHomeDirectory`, `JSONLHeadTail`, `JSONLLineScanner`, `Base32`.

What stayed here is what needs Vibe Bar's *billing* vocabulary or its
app: `MCPServer` and its tool catalog, DTOs and resource catalog;
`Harness+Quota.swift`; `CostUsageScanner`; everything quota-shaped.

`Sources/VibeBarCore/Compat/AgentSessionKitReexport.swift` is the seam.
It `@_exported import`s the package — so no call site needs a second
import — and supplies the defaults the package refuses to invent for its
host: `~/.vibebar/mcp.sock`, the `--mcp-stdio` flag, `VIBEBAR_MCP_SOCKET`
and the "Vibe Bar is not running" message. Add host-shaped defaults
there, not in the package.

**Who owns which side of the line.**

| Concern | Lives in | Why |
| ------- | -------- | --- |
| Session discovery, per-harness adapters, transcript parsing | kit | Provider-agnostic, testable without a network, useful to any host. |
| `SessionIndexStore` / `SessionIndexService` (SQLite + FTS5) | kit | Same. The index location is a parameter, never a constant. |
| `SessionDeleter`, deletion planning, `LiveSQLiteReader` | kit | The containment and symlink rules belong next to the adapters that define the roots. |
| `SessionTrasher`, `SessionConverter` | Vibe Bar (Core) | Host actions built only on the kit's public adapter API (`roots`, `deletionPlan`, `extractMetadata`); they restate `SessionDeleter`'s fence (`SessionPathFence`) rather than change the kit. Folding the Trash step into `SessionDeleter` upstream would let the restatement go. |
| `Harness`, `HarnessCatalog` — the **usage** axis | kit | Naming a CLI is not naming a billing plan. |
| MCP transports + JSON-RPC primitives | kit | A socket and a byte pump have no opinions about Vibe Bar. |
| `RealHomeDirectory`, `JSONLLineScanner`, `JSONLHeadTail`, `Base32` | kit | Shared primitives with the same invariants on both sides. |
| `MCPServer`, its tool catalog, DTOs, resource catalog | here | Vibe Bar's own dispatch, over the kit's transport. |
| `Harness+Quota.swift`, `CostUsageScanner`, everything quota-shaped | here | The **billing** axis — plans, prices, companies, windows. |
| The `~/.vibebar/mcp.sock` default, `--mcp-stdio`, the "not running" message | here | Host-shaped defaults the package refuses to invent. |

**Where it comes from.** `Package.swift` pins the package to an exact
tag on GitHub (`.package(url: "https://github.com/AstroQore/agent-session-kit.git",
exact: "0.17.0")`), so a plain clone builds and a release build resolves the
same package the developer built against — `Package.resolved` is
gitignored here, and the exact pin is what stands in for it.

**It is linked statically.** The kit is compiled into `Vibe Bar.app`'s
executable. There is no framework in `Contents/Frameworks/`, no dylib, and
nothing on disk to swap. Two consequences that matter more than they look:

- The only way to know which kit is inside a build is
  `AgentSessionKitInfo.version`, a constant the package pins to its own
  changelog with a test.
- **A kit tag is not a Vibe Bar release.** Tagging `0.4.0` over there
  changes nothing for a single user until this repository bumps the pin
  *and* ships a build. After merging a bump, cut a dev build (§ 12) —
  otherwise the newest kit exists only in `main`.

**Bumping the pin.**

- *By hand:* edit the one line in `Package.swift`, edit the version named
  in this section, read the kit's release notes for anything that needs a
  call-site change, check `THIRD_PARTY_NOTICES.md` still describes it
  correctly, then run the full § 9.3 check list. Commit subject
  `Bump agent-session-kit to X.Y.Z`.
- *By workflow:* `.github/workflows/bump-agent-session-kit.yml` runs daily
  and on demand. It reads the current pin, asks GitHub for the kit's newest
  release, and — when that release is newer — opens
  `chore/bump-agent-session-kit-X.Y.Z` with both edits and the release
  notes linked in the body. It never merges anything.

  With the default `GITHUB_TOKEN`, GitHub **will not run CI on a
  bot-opened PR** (a deliberate loop-prevention rule). Close and reopen the
  PR, or push an empty commit to it, to get the checks. Adding a
  `VIBEBAR_BOT_TOKEN` repository secret — a PAT with `contents:write` and
  `pull_requests:write` — removes that step; the workflow prefers it when
  present.

**Where a user sees it.** Settings › System › **Components** shows
`agent-session-kit` with the bundled `AgentSessionKitInfo.version`, a
"bundled" badge, links to that release's notes and the repository, and a
**Check for kit updates** button. The button is the only thing that opens a
connection — no launch check, no timer, no check-when-the-pane-appears —
and `ComponentUpdateChecker` caches the answer in memory for six hours.
When a newer kit exists the row reads *"Newer kit X.Y.Z available — ships
with the next Vibe Bar build"*. Keep that phrasing, or an equivalent one
that is equally clear: the app cannot install a kit release, and a row that
sounds like it can is a bug in the copy.

**Working on both at once.** To build Vibe Bar against a local checkout of
the package (say, to try a kit change before it is tagged), use SwiftPM's
edit mode rather than editing `Package.swift`:

```sh
swift package edit agent-session-kit --path ../agent-session-kit
# … build, test …
swift package unedit agent-session-kit
```

`swift package edit` records the override in `.swiftpm/` (gitignored), so
it never reaches a commit, and `unedit` returns to the pinned tag. Never
commit a `Package.swift` that points at a local path or an untagged branch:
a release build resolves from a clean checkout and would fail, or worse,
silently resolve something else.

The kit's own conventions — conventional-commit subjects, Keep a Changelog,
bare `X.Y.Z` tags, and `RELEASING.md` — are that repository's, not this
one's. Use them when working there.

## 3. Toolchain Prerequisites

All must be true on the build machine:

- **macOS 26 (Tahoe) or newer.** `sw_vers -productVersion`.
- **Xcode 26 with the Swift 6.2 toolchain.**
  - `xcode-select -p` must point at a working Xcode app, not just
    `CommandLineTools`. If wrong:
    `sudo xcode-select -s /Applications/Xcode.app`.
  - `swift --version` must report Swift 6.2 or newer.
- **`git`, `codesign`** on `PATH`. **`gh`** is only required if you will
  also open a PR.

You do **not** need an Apple Developer account. The packaging script
ad-hoc signs the bundle so it runs on the local machine.

## 4. Build, Test, Package, Install (zero to running)

This sequence assumes a fresh checkout and ends with a runnable Vibe Bar.

### 4.1 Get the source

```sh
git clone https://github.com/AstroQore/vibe-bar.git
cd vibe-bar
```

If you already have a clone:

```sh
cd /path/to/vibe-bar
git status
git rev-parse --abbrev-ref HEAD
```

### 4.2 Verify the toolchain

```sh
sw_vers -productVersion        # 26.x or newer
xcode-select -p                # /Applications/Xcode.app/...
swift --version                # 6.2.x or newer
```

If any check fails, stop and surface the failure rather than letting the
build fail in a more confusing place later.

### 4.3 Run unit tests

```sh
swift test
```

About 90 tests run; **all** must pass. If any fail, stop and surface the
failure to the user. Packaging on top of broken core logic produces a
broken app.

### 4.4 Build and package the `.app` bundle

```sh
./Scripts/build_app.sh           # default configuration = release
./Scripts/build_app.sh debug     # faster compile, slower runtime
./Scripts/build_app.sh release   # what end users get
```

What the script does (so each phase in its output is recognizable):

1. `swift build -c <config>`.
2. Resolves the executable path with
   `swift build -c <config> --show-bin-path`.
3. Deletes any old `.build/Vibe Bar.app` and creates a fresh bundle
   skeleton under `.build/Vibe Bar.app/Contents`.
4. Copies the freshly built `VibeBar` executable into
   `Contents/MacOS/VibeBar`.
5. Copies SwiftPM's generated `VibeBar_VibeBarCore.bundle` into
   `Contents/Resources`; `PricingResolver` checks this installed-app
   location before falling back to `Bundle.module`.
6. Copies the versioned `Sparkle.framework` tree under
   `Contents/Frameworks`, preserving symlinks and executable permissions.
7. Copies `Resources/Info.plist` into the bundle.
8. Compiles the layered app icon `Resources/AppIcon.icon` with
   `xcrun actool` (`--app-icon AppIcon`, `--platform macosx`, the
   bundle's `LSMinimumSystemVersion`) into `Contents/Resources/Assets.car`,
   copies the flat fallback `Resources/AppIcon.icns` beside it, and merges
   the keys actool emits (`CFBundleIconName`, `CFBundleIconFile`) into the
   built `Info.plist`. A missing `actool` or an empty result fails the
   build. See `docs/DESIGN.md` § 7.1.
9. Writes `Contents/PkgInfo`.
10. Signs Sparkle's nested helpers in the documented order, then signs the
   outer app with `Resources/VibeBar.entitlements`.
11. Runs strict deep signature verification.

The output bundle is `.build/Vibe Bar.app` (the bundle name has a
literal space).

### 4.5 Verify the bundle's entitlements

```sh
codesign -d --entitlements - ".build/Vibe Bar.app"
codesign --verify --deep --strict ".build/Vibe Bar.app"
```

Vibe Bar runs **unsandboxed**. The entitlement output should be an
empty `<dict/>` plist (see `Resources/VibeBar.entitlements`). It must
**not** contain `com.apple.security.app-sandbox`. If
`app-sandbox` reappears in the output, something in
`Resources/VibeBar.entitlements` or `Scripts/build_app.sh` has
regressed — stop and surface the regression rather than shipping a
sandboxed bundle (the misc-providers integration depends on
non-sandboxed file/process access — see § 6).

### 4.6 Smoke-test the bundle

```sh
open ".build/Vibe Bar.app"
```

A menu-bar item should appear on the right of the macOS menu bar. If
macOS reports the bundle as damaged, see **§ 10. Common Build/Run Failures**.

After it launches, confirm the sandbox container is **not** being
created:

```sh
ls ~/Library/Containers/com.astroqore.VibeBar/Data/ 2>&1
```

This should error with `No such file or directory` because the app
runs unsandboxed. If the directory does exist and contains any
real-home contents (e.g. a parallel `.codex/`, `.claude/`, or
`.vibebar/`), a previous sandboxed build left it behind — delete it:

```sh
rm -rf ~/Library/Containers/com.astroqore.VibeBar/
```

Confirm the real persistence root is healthy:

```sh
ls -la ~/.vibebar/
```

The directory should hold the regular `settings.json`, `quotas/`,
`cost_history.json`, etc. See **§ 6. Home Directory** for the rationale.

### 4.7 Offer to install into `/Applications`

After the smoke test succeeds, **ask the user whether to install Vibe
Bar into `/Applications`.** Do not move the bundle without asking — the
user may prefer to keep iterating from `.build/Vibe Bar.app`.

If the user agrees:

```sh
osascript -e 'tell application "Vibe Bar" to quit' 2>/dev/null || true
rm -rf "/Applications/Vibe Bar.app"
mv ".build/Vibe Bar.app" "/Applications/Vibe Bar.app"
open "/Applications/Vibe Bar.app"
```

If the user declines, leave the bundle at `.build/Vibe Bar.app` and tell
them how to launch it (`open ".build/Vibe Bar.app"`).

This step is macOS-only (Vibe Bar does not build for any other
platform), so `/Applications` is always the right destination when the
user says yes.

### 4.8 Quick reference

A fast compile-only check (no bundle, no signing):

```sh
swift build
```

Re-verify an existing bundle without rebuilding:

```sh
codesign -d --entitlements - ".build/Vibe Bar.app"
codesign --verify --deep --strict ".build/Vibe Bar.app"
```

## 5. Local Runtime State (where the app writes)

Vibe Bar persists derived data under the user's **real** home directory:

```text
~/.vibebar/
├── settings.json
├── quotas/
├── cost_snapshots/
├── scan_cache/
├── scan-cache-*.seen
├── service_status.json
├── cost_history.json
├── subscription_history.json  (cycle summaries, credit records and replay checkpoints)
├── subscription_history.json.before-derivation (one pre-upgrade recovery copy)
├── subscription_history.readings.sqlite3 (per-reading reset journal)
├── usage_events.sqlite3        (local usage ledger)
├── usage_authority_prices.json (last five resolved price tables for takeover comparisons, plus one optional .bad copy)
├── sync/                       (opt-in device sync state)
├── mini_window_geometry.json
├── api_credit_history.json   (recent API grant balance observations)
├── quota_alert_state.json      (what quota alerts were already sent, see below)
├── session_structure.sqlite3   (derived turn/step outline + stats, see below)
├── session_activity.sqlite3    (derived tool / skill counts for the Usage page, see below)
├── memory/           (memory engine sidecars, see below)
│   ├── device_id     (random per-Mac id for the § 12 generator rule)
│   └── <vault id>/   (index.sqlite3, usage.sqlite3, corrections.sqlite3, state.json)
├── model_usage.json            (model layer's daily counts and last error category, § 7)
├── remote_core.json             (workspace binding and public roster; no credentials)
├── remote_usage.sqlite3         (decrypted remote usage and relay cursor)
├── session_insights.json       (session intelligence: per-purpose daily counts, work-category verdicts, accepted/ignored project suggestions, announced turns, § 7)
├── skills.json      (registered skills and projection receipts)
├── skill_tidy_keep_both.json (dismissed copy/shared fingerprint pairs)
├── skill_backups/
│   └── tidy/<batchID>/ (undo manifest and original directories)
└── mcp.sock          (socket, 0600, only while the app runs — see § 5.1)
```

If you are debugging odd behavior, that directory is the place to look.
Deleting it resets the app to first-run state.

`memory/<vault id>/` is the memory engine's cache for the bound Obsidian
vault (`docs/memory-engine.md` § 5; code in `Sources/VibeBarCore/Memory/`).
`index.sqlite3` holds one row per note (its parsed front matter as JSON),
chunks split on headings then paragraphs to ~1 200 characters, an FTS5
trigram table over chunk text, headings and titles, the wikilink graph, and
an (empty unless an embedder is configured) embeddings table; a schema
version other than the current one is deleted and rebuilt, never migrated.
A rebuild swaps through an `index-swap-*` placeholder in the same directory
(never the system temp folder), cleared when the engine opens.
`usage.sqlite3` counts retrievals per note and device and keeps local MCP
query events (§ 7). `corrections.sqlite3` holds temporary session corrections.
`state.json` records the last full scan, the last brief day and
writes that were started but not finished. Deleting the directory drops
temporary corrections and requires a vault re-index. The vault id becomes a
folder name only after `MemoryVaultRegistry.isSafeVaultID` accepts
it as one safe path component. Indexing is incremental by size and mtime,
commits in batches (so an interrupted first index resumes), runs off the main
actor inside the `MemoryEngine` actor, awaits between batches so reads
interleave, and waits while Low Power Mode or serious / critical thermal
pressure lasts. FSEvents on the vault (`MemoryVaultWatcher`, dot-folders
ignored, 1.5 s debounce) triggers a reconcile; the stream retains the
callback's context and `stop()` runs on the callback queue, so nothing fires
after it returns. A rebuild asked for during a pass is run by that pass.
`MemoryController` opens, keeps and drops the engine as
`MemoryEngineLifecycle` decides (evaluation tickets, engine generations, a
paused binding keeping its engine and watcher); note bodies are never
logged — only counts and timings.

### Subscription resets

The subscription history actor serializes the percentage journal next to
`VibeBarLocalStore.subscriptionHistoryURL`. SQLite schema 1 has a
`readings(t REAL, payload TEXT)` table and a time index. Time is seconds
since the Foundation reference date. Each payload holds the reading UUID,
account and bucket keys, provider, acceptance and query times, percentage,
optional deadline and window length, idle and rolling flags and optional
plan and poll interval. A refresh appends in one transaction. A patch to the
same lane and UUID replaces the payload at its original acceptance time.
A clock correction removes invalid future readings in that transaction.
A writable open recovers interrupted commits. A corrupt journal and its
sidecars are quarantined together before rebuilding. Future schemas stay in place.
Missing evidence freezes the saved projection and JSON writes continue. No history writes go through AppSettings.

`ResetDerivation.swift` replays a lane from its open-cycle summary. The
initial horizon is 72 hours with a day of overlap. Keep transitions that
straddle the cut together. Verify split replay against full replay before
advancing a checkpoint, including when capacity is paused. Each lane
retains all readings after its checkpoint. A successful JSON save precedes compaction
and incremental vacuum. A prefix without a deadline or seed can advance
with an empty summary. The JSON retention cutoff fences expired inactive
lanes until their rows are deleted. A migration that changes an open window
must also update its checkpoint. Explicit erase removes the journal, its
quarantined copies and the one-time migration backup. After quitting, rollback
is possible by restoring the original JSON from the backup and setting the journal aside.

For offline review, build once with `swift build --product ResetAudit`.
Use a copy of the history and a standalone SQLite backup made with the
SQLite backup API. Copying just the main database of a live WAL store can
omit committed rows. Then run this binary directly, offline, from the checkout.

```sh
.build/debug/ResetAudit /path/to/subscription_history.json /path/to/fill_timeline.sqlite3
```

The command previews the migration in memory and opens SQLite immutable
and read-only. CSV bucket numbers are local to the report. Seconds are
relative to the first history sample in each lane. Missing values stay
blank. Append `--bucket-hint` to include the provider enum and a coarse
window class without account or bucket identifiers. The audit cannot recover readings overwritten within a fill slot.

**A state file that is there but unreadable is unknown, never empty.**
The small JSON files nothing can rebuild — `cost_history.json`,
`subscription_history.json`, `chatgpt_chat_learning.json`,
`antigravity_model_labels.json`, `quota_alert_state.json` — go through `LastGoodStateFile`
(`Sources/VibeBarCore/Storage/`): before each write the valid generation
it replaces is kept as `<file>.bak` (a hard link, no byte copy), an
invalid one is copied aside as `<file>.bad-<UTC yyyyMMddTHHmmssZ>` (the
newest three are kept). A failed quarantine copy or an existing primary
that cannot be read within the size limit blocks replacement. A read of a
damaged file can recover the `.bak`. Subscription history uses that backup
in memory only when the primary exceeds the size limit, cannot be read,
or has a newer schema. When neither generation decodes, the store keeps
working in memory and leaves the primary in place. A *missing* file is a
legitimate empty start and never looks at the `.bak`.
Quota refreshes use the same quarantine helper for undecodable current
and legacy caches, with a shared three-copy limit under the hashed name.
A failed copy stops the refresh from replacing or removing the old files.
Other rebuildable caches (`cost_snapshots/`, pricing, service status) rebuild
directly. The per-tool SQLite databases in `scan_cache/` also preserve
evidence for history corrections and Gemini CLI chat/telemetry deduplication.
Each sibling `scan-cache-<tool>.seen` marker records that a scan cache has
existed. A marker with a missing database triggers lossy recovery. History
corrections pause when earlier scan evidence is lost. Gemini CLI also
withholds new snapshots if its SQLite coverage cannot be recovered. A
leftover legacy JSON can predate later scans and cannot prove full coverage
once a SQLite generation is known to have been lost. Quit the app before
backing up or restoring the cache
directory and its matching markers as one set. To start over, use
**Settings → Cost Data → Clear cost data**, then **Rescan cost logs**.
Rebuilt history is limited to usage still present in local logs.

The forecast timeline quarantines unusable SQLite databases and their sidecars in up to three sibling
directories before rebuilding. A read-only probe leaves newer schemas
in place, including their WAL, and disables the timeline for that run.
A new store that holds unrebuildable state should read with
`StateFileRead` and refuse to write on `.unreadable`; the shape to avoid
is `(try? load()) ?? []` followed by a save. `settings.json` has its own
two-writer rules and gets no `.bak` — restoring one would roll back the
other client's keys — but an unparsable one is copied to
`settings.json.bad-<time>` before the launch-time defaults replace it.
`QuotaCacheWriter` also sweeps `quotas/` once per launch for
`quota-v1-<sha256>.json.sb-XXXXXXXX-YYYYYY` — the temporaries of an
`.atomic` write killed before its rename — older than ten minutes, and
nothing else (`AtomicWriteLeftovers`).

`api_credit_history.json` holds seven days of timestamps and balances per
hashed API grant ID. It records successful provider reads for started,
unexpired grants with a total and an expiry. The latest point in each hourly slot is
kept alongside the current baseline. An increase restarts the series at the
new balance. The actor uses `LastGoodStateFile` and runs in memory when the
primary is unreadable. No balance observations are included in device sync.

`quota_alert_state.json` is the quota alerts' record of what was already
said, owned by `QuotaAlertStateStore` (Core, an actor). It records the silent
first look and keeps threshold marks by account, bucket and fixed deadline.
An undated mark carries a nil cycle until usage falls below the threshold.
For a fixed deadline, a matched redemption or three distinct, materially
lower readings below the threshold re-arm the alert. Partial counts survive
a restart. The store writes only on state changes. Settings live in
`AppSettings.quotaAlerts`. It keeps a `.bak` like the files above, but its
loss is mild by design: an account with no record gets a silent first look
again, so the worst case is one missed alert, never a burst of repeats. An
unreadable file is left alone and the store runs in memory.

`session_activity.sqlite3` is the Usage page's second sidecar, written by
`SessionActivityStore` (`Sources/VibeBarCore/UsageDashboard/`): one row per
scanned session file holding its tool-call counts by tool name and
category, its skill invocations and its 5-minute activity slots — counts
and names only, never a prompt or a result. `SessionActivityScanner` fills
it in the background while the Usage page is visible, under a per-round
budget (64 files / 384 MB, files over 1 GB skipped), and it follows the
same invalidation rules as `session_structure.sqlite3`: a row is keyed by
`source_path`, valid only for the `(mtime_ns, size)` it was scanned at and
the current scanner version, and deleting the file costs a re-scan and
nothing else.

`session_structure.sqlite3` is the host-side sidecar written by
`SessionStructureStore` (`Sources/VibeBarCore/SessionStructure/`): one row
per Codex / Claude session file holding its stats, a per-turn outline
(boundaries, byte offsets, every per-turn counter, usage, and a prompt
preview of at most 120 characters) and Claude's sidechain rollups (counts,
usage, models) — never a message body. It is derived
data, kept apart from the kit's `session_index.sqlite3` because that schema
is a cross-language contract this app does not extend. A row is keyed by
`source_path` and is valid only for the `(mtime_ns, size)` it was parsed at
and the current `SessionStructure.parserVersion`: either moving makes it a
miss, and rows from another parser version are deleted when the store
opens. Deleting the file costs a re-parse and nothing else; a file SQLite
reports as not-a-database is rebuilt in place, and one that cannot be
opened at all degrades the store to "always miss". The parsers only read
the session logs; the one other input, `~/.codex/state_5.sqlite` (Codex's
own thread table, used for `tokens_used` when a rollout carries no
`token_count`), is opened `SQLITE_OPEN_READONLY` with a 100 ms busy timeout
and skipped on any error.

Keychain stores one Vibe Bar credential Vault
(`com.astroqore.VibeBar.credential-vault` / `vault-v1`). Its versioned
JSON payload keeps OpenAI / Claude / Gemini / Grok Web cookies logically
split by source (`browser` vs `WebView`), plus the resolved Claude
organization ID, the OpenAI Platform session (§ 7) and misc-provider secrets.
It also holds the version, mailbox and opaque subject ID for reading-bound
quota identities. `quota_account_readings.json` holds the matching subject
and reading IDs and sampling intervals without mailbox data.
The single-item design is intentional: ad-hoc rebuilds change the app's Keychain ACL identity, so
Vibe Bar performs one non-interactive Vault lookup instead of one lookup per
secret. Do not add a password-assisted bulk-repair Settings page: it reopens
stale per-secret items and recreates the prompt storm this Vault replaces.
Inaccessible stale entries fail closed and are re-imported from the owning
provider's settings. Never put external CLI credentials or browser Safe
Storage keys in this Vault. Legacy plaintext cookie files under
`~/.vibebar/cookies/` may be read once for migration and must be deleted
immediately afterward. The app reads Codex, Claude and Grok CLI
credential files and their session JSONL logs and treats them as
read-only inputs, with one narrow exception: after an OAuth refresh it
writes the renewed tokens back to the CLI's own credential file
(`~/.codex/auth.json` via `CodexCredentialReader.saveOAuth`,
`~/.grok/auth.json` via `GrokCredentialsStore.writeRefreshed`; see § 7).

There are exactly two exceptions. The first is whole-session removal,
only when the user explicitly asks for that session to go from the
Workbench's Sessions page, and it is recoverable: `SessionTrasher`
(`Sources/VibeBarCore/Services/`) moves the session's own log files — the
log and the companion files or folder its adapter's deletion plan names —
to the system Trash through `FileManager.trashItem`, the session log last.
It is fenced exactly like agent-session-kit's `SessionDeleter` — every
target is canonicalized and must resolve strictly below one of the owning
adapter's provider roots, a target that is itself a symlink is refused,
and the session file is re-parsed immediately before anything moves so a
stale summary cannot remove a different session. When the Trash is
unavailable (a volume without one), nothing is removed in its place: the
page says so and asks, and only if the user then picks Delete Permanently
does `SessionDeleter`, with its own identical checks, remove what is left
for good. The Trash operation is injected, so tests never touch the real
Trash. The second exception is session conversion, which only ever
*creates* a new file in Claude Code's or Codex's own session store through
`SessionConverter`, on the terms set out in § 7. Vibe Bar never edits the
*contents* of an existing session file, never deletes a credential file
at all, and other removal operations are limited to the explicitly
documented resource manager allowlists in § 7.

Exporting a session as Markdown (the conversation's More menu) is not an
exception to any of this: `SessionMarkdownExporter` writes exactly one file,
the one the user picked in `NSSavePanel` — an explicit user save, never a
path the app chooses, and never into an agent's directory on its own.
The Usage page's "Export CSV…" (`UsageStatsViewModel.exportRequestsCSV`)
follows the same terms: one file, the one the save panel returned, holding
the request rows the page's filters and search select
(`UsageRequestCSV`, Core), with e-mail addresses in titles and paths masked
through `EmailMasker` and the home directory written as `~`. The document
is written to a hidden `.<name>.<uuid>.partial` file beside the chosen one
and moved over it only if the export was not cancelled
(`UsageRequestCSV.write`); a cancelled or failed write removes that file.

**Deletion is a per-session decision.** The Sessions page and Trash
ask the owning adapter's supportsDeletion(for:) before offering or
performing a removal. Provider-wide defaults still apply to adapters
whose stores share one policy. Grok Build's unified CLI and desktop
host sessions are read-only, and legacy Grok CLI sessions can still
be removed under their original roots. The deletion plan, root fence,
symlink check, and session-ID revalidation also apply to permanent deletion.
For read-only stores, these
adapters open the SQLite stores through the package's
`LiveSQLiteReader`, which only ever
opens the real file `SQLITE_OPEN_READONLY` and falls back to a private
temp-directory snapshot it deletes again.

### Device sync v2 Core

`Sources/VibeBarCore/DeviceSync/` implements the v2 client on top of
`Sources/VibeBarSyncKit/`. The kit's `SyncJSON`, `SyncCrypto`,
`SyncRoster`, `SyncKeyPacket`, `SyncRecords`, `SyncPairing` and
`SyncUsage` hold the deterministic wire and verification rules, with
`SyncIdentity`, `SyncRelayClient`, `SyncDatabase`, the `usage_token_day`
and `usage_cost_day` validators, `SyncCollection`'s shared names and
payload bounds, and the `ToolType` cases those rules name. `SyncStore`,
`SyncIdentityStore`, `DeviceSyncEngine` and the enrollment flow live in
the kit too; Core adds the Mac's home directory, credential vault, system
events, demo-mode switch (`SyncStoreMac`, `SyncIdentityStoreMac`,
`DeviceSyncEngineMac`) and every index and collection service as
extensions. `SyncViewer` and `SyncViewerPayloads` are the read side a
phone shows; they decode the same documented payloads the Mac services
write, and `DeviceSyncViewerTests` holds the two to one wire form.
`SyncQuotaForecast` (lane decode, normalisation, `merged`), `QuotaPaceForecast`
and the bucket model are in the kit as well, so `SyncViewer.quotaForecast`
computes a synced bucket's forecast by the Mac's rule for an account another
device last read; `DeviceSyncViewerForecastTests` compares it with
`QuotaService.paceForecast`.
The pure presentation rules both clients draw quota with live in the kit
too — company order and membership (`ToolTypeCompanies.swift`),
`QuotaBucketGroups`, `QuotaGroupLabelLocalizer`, `ProviderPlanDisplay` —
and `SyncQuotaLayout` turns a viewer's synced accounts plus the Mac's
published `presentation` and `shared_pool` decision into the Mac's card
structure; change those rules there, never in a copy. A layout decision the
Mac makes from state a viewer cannot judge (The X Subscription pool) is
published as that decision, never re-derived on the viewer. The viewer reads usage days, session blocks and
transcripts through `SyncStore.visiblePage` (kind-filtered in SQLite,
size-bounded, paged, rescanned when the collection changed during the
read): never add a viewer read that loads a whole collection. `DeviceSyncEngine.restoreFromDisk()` lets a client show what
it already verified before `start()` reaches the network.
A phone joins with `SyncJoinRole.viewer`: the roster records a `source`
entry with `SyncJoinRole.viewerGrants`, so the roster wire and Relay are
unchanged. After a change to the kit, also build it for iOS:
`xcodebuild -scheme VibeBarSyncKit -destination 'generic/platform=iOS' build`.
**Shared usage trial rollback.** Once any Mac has tried shared totals,
every rollback build must include #630. Preserve retirement and withdrawal
handling even when the feature is unavailable.

`SyncStore` writes under `VibeBarLocalStore` in `sync/sync.sqlite3`.
Stage feed pages and advance their opaque cursor in one transaction.
Advance visible records only after a drained page verifies the head and
its bucket commitments. Keep exact pending commit bytes and plaintext
before sending. Unknown SQLite schema versions are read-only errors.

`SyncIdentityStore` uses the existing non-interactive credential vault.
A configured identity with unavailable keys must fail closed. Hold the
identity lock while the engine is active. `SyncRelayClient` accepts HTTPS
origins and disables redirects. Test injection permits loopback HTTP.
Keep credential material, encrypted bodies, and payloads out of logs.
`DeviceSyncEngine` performs network, cryptographic, and database work
away from the main actor and stays disabled in demo mode. Foreground
operations and feed application take a cancellable FIFO permit. Network
long polls and retry sleeps release the permit. A startup fetch failure
leaves polling active. Wake and network restoration reset the device
presence baseline. `poke()` interrupts local backoff and preserves
server-imposed cooldowns, including the ten-minute wait after a 401.

`leave()` clears local membership transactionally and never changes the
Relay roster. A durable retirement marker allows deletion of the old
vault entry after a locked vault becomes accessible or the process
restarts. The sync directory is owner-only and its database and WAL
sidecars are mode 0600. UI callers use `DeviceSyncControlling` and
`SyncDeviceInfo`. A disk restore leaves peer presence unknown while retaining
revoked, conflict, and incomplete states. The first successful feed drain
at startup or after wake or reconnect seeds peer freshness from the visible
heartbeat's `at`. Freshness lasts twice the declared interval, with the
interval capped at 3,600 seconds. Future skew through 60 seconds counts as age zero. Missing
timestamps and larger future offsets leave presence unknown at the baseline.
A usable sleep heartbeat reports asleep. Expired heads stay stale or asleep
across presence resets in the same engine until the head advances. After the
baseline, each advancing head uses the new payload's sleep flag and the
local monotonic clock. Revoked, conflict, and incomplete states take
precedence throughout.

Tests use temporary homes, synthetic credentials, injected transport and
clock, and a loopback Relay when `VIBEBAR_RELAY_SOURCE` is set. With it,
`OfficialRelayIntegrationTests` also starts a loopback stand-in for the
control plane, and with `VIBEBAR_PROBE_SOURCE` (plus `VIBEBAR_PROBE_PYTHON`
for an interpreter with `cryptography`) `DeviceSyncProbeWriterTests` drives
the real Linux probe through join, run-once and migrate.

A `403 workspace_suspended` is not a permission failure:
`SyncRelayError.workspaceSuspended` becomes `SyncDeviceState.suspended`,
the engine keeps its context, keys and outbox and keeps polling with a
backoff of at least `SyncRelayError.suspensionRetry` and at most five
minutes, every other entry point (an unfinished join's `completeJoin`, a
resumed `join`, `prepareRecovery` and both of `completeRecovery`'s
publication paths included) meets the same restriction meanwhile, and
the first successful request after the resume returns to normal and sends
what waited. Every other 403 is still `.forbidden`. A roster entry's
`SyncDeviceRole` is read from its grants (`SyncRoster.Device.role`): a
`source` that writes usage and reads nothing is a writer (a Linux probe),
one that reads presence and writes no usage is a viewer.

`SyncUsagePublisher` reads `usageSyncPage` in UTC hours, commits changed
parts, and retains acknowledged parts for 400 days. Acknowledgement, content
digest, private directory attribution and outbox removal share one transaction.
A backfill publishes an incomplete head until all parts are acknowledged. The
directory settings belong to the normal `AppSettings.deviceSync` merged write
contract. Project exclusions withhold the project field while keeping the
event's tokens and cost. The local writer keeps enough directory attribution
to change the exclusion on a previously published detail hour after the
original ledger folded it.

When a full member sees a roster that predates this client, it appends the
missing collections through `ensureCollections`. Every active full member
and recovery receives generation-1 packets in the roster transaction. A
competing publication is retried against the verified chain. Unknown
collections keep their roster grants and keys and their payloads are ignored.

A joined device enables usage, quotas and the session index by default.
Quota snapshots share percentages, reset and fetch times, plan and bucket
labels, the flags needed by the estimator, and an optional per-bucket product
split (`shares`) whose labels are limited to `QuotaShareVocabulary.syncLabels`
with everything else summed into `Other` by publisher and reader alike. A workspace-keyed HMAC
identifies an account independently of amount consent. Published labels keep
stable plan, model and window descriptions. Only explicit per-installation
consent includes structured quota amounts. Withdrawal replaces or deletes
the snapshot before other collections publish, including after restart.
Refresh, alerts and capacity attribution use the
local cache. The menu bar, popover, mini windows, E-ink assembly and
`quota.get` share the latest matching display snapshot. Accounts without
a portable provider ID or email remain scoped to their reporting device.
The writer rebuilds the snapshot from current automatically
polled accounts, including core accounts hidden on the Overview. Writers and the Mac sync reader cap quota snapshots at 30 days from their fetched_at.

The quota scope includes `quota-forecast`, an incremental collection of
bounded sampling and completed-cycle lanes for the same account and bucket.
Validate input and merge and cache the lanes off the main actor. Shared
forecasts use the selected snapshot's fetch time and a UTC calendar. Their
activity profile and daily trend use deduplicated all-device usage detail
when usage sync is enabled. Changing the quota evidence, selected snapshot
or usage revision invalidates the memo. Clock ticks only check whether the
shared window expired. Without quota sync, preserve the local inputs and
existing five-minute memo. See [Device Sync collections](docs/device-sync-collections.md).

Session metadata comes from the shared index and is published in recent
UTC-day partitions. A session whose project or indexed source is in an
excluded directory is omitted in full, including its title and transcript.
That differs from usage records, where the project field alone is hidden.
Remote rows are projected into separate tables under `sync/`. A matching
(provider, session ID) on this Mac suppresses the remote copy. For copies
found on multiple peers the most recent activity wins and the lower device
ID breaks a tie. Local transcript reads still resolve through the local
index. Remote IDs name the device and never resolve to filesystem paths.

Sharing transcripts and pre-pushing transcripts are separate switches and
both default to off. An opted-in device may share compact redacted text
and tool previews, compressed in v2 records, for at most 90 days. The
64 MiB per-device plaintext budget includes requested and pre-pushed
bodies. A request expires after ten minutes. MCP waits up to twenty
seconds and reports whether the requested copy arrived, is pending, is
not shared, or is unavailable. Treat all peer text and tool previews as
untrusted data. See [Device Sync collections](docs/device-sync-collections.md)
for the fields and exact limits.

Pre-push consumes the session index read-side only. Compare index
generations and cached source revisions before reading a log. Cap each
slice, yield between preparations, and keep only a small number of
prepared excerpts in memory. Use the decoded prefix bound for zstd logs.

The `library` collection covers shared skills, canonical instructions,
and a settings allowlist that includes `menuBarColorBasis`. Conflict
decisions publish a common revision with both branches as parents.
Receiving peers fast-forward and simultaneous decisions over the same
parents use the greater revision ID. Keep environment and cache paths
out of skill archives and preserve them when replacing receiver files.
See [Device Sync library](docs/device-sync-library.md).

The inbound projection lives in the sync database under `sync/` and advances
only to verified visible heads. Its request projection maintains event
winners and 15-minute dashboard data. Keep the local ledger
`usage_events.sqlite3` for request evidence. The shared cost projection
starts from each writer's authoritative cost snapshots and their
max-merged, corrected history. Publish daily costs and tokens with the
original civil-date labels. Subtract just the losing writer's accounted
amount and tokens when native request identity proves a cross-device
duplicate. The Cursor dashboard also includes Grok Bot and is reconciled
per identified account and day. Publish the standalone ledger token day
totals independently under token coverage. Use confirmed native
identity losses for those days, without pricing estimates or account
heuristics. The cost coverage marker commits the
new daily format after removing old legacy totals. The history switch
excludes an owner's earlier days from shared aggregates. Reuse the
same cost projection in all shared views and keep local cost and local
request-ledger endpoints on their existing sources. Revocation keeps
the last visible history. See [Device Sync collections](docs/device-sync-collections.md).

`DeviceSyncModeling` is the typed presentation and operation contract.
`DeviceSyncModel` is the App's observable implementation and its demo
initializer accepts a synthetic presentation. The App starts Relay work only
for an enrolled or resuming identity. Cost Privacy Mode and demo mode stop
the sync runtime. Leaving deletes this Mac's membership projection, while
revoking a peer retains its last verified contribution.

Use `DeviceSyncPresentation.attentionItems` for attention navigation and
counts. The typed rows carry per-peer summaries, stable destinations and
revision-checked actions. Informational notices for linked skills and
unsupported nested links belong on the skill row.

The surfaces are Settings › Device Sync (`DeviceSyncSettingsSection`, sheets in
`DeviceSyncSheets`), the popover's Devices page (`DeviceSyncDeviceCards`, above
the previous remote feature's machines) and the Usage page's device filter.
Which state shows what, every failure's sentence, and the parsing of pasted
codes live in Core's `DeviceSyncDisplay`, tested. Two rules: a device that is
merely shut is never alarming, and the recovery key and pairing codes exist in
the model only while their sheet is open (`closeFlow()`), are copied with the
concealed-pasteboard marker, and are never written or logged.
`VIBEBAR_DEMO_DEVICE_SYNC=<scenario>` (`DeviceSyncDemo`) gives a demo launch an
invented group or opens one of the sheets; `healthy`, `waiting`, `attention`
and `quiet` add every kind of data, remote sessions and transcripts, library
items in each relation, a synced quota and a multi-device overview, with
`VIBEBAR_DEMO_REMOTE_SESSION=<n>` and `VIBEBAR_DEMO_SYNC_OPEN=<card|skill:name|offered|resolve>`
opening one of them.

Shared totals appear as one row after "Usage and cost" in "What syncs",
one switch per Linux machine in place of "Cost aggregation", questions in the
pending list, and the time, notes and unavailable state of the Overview's
cost card. `SharedUsageSurface` (Core, tested) maps `SharedUsageState` to all
of them, and `SharedUsageStep` decides what a result means for a request.
`DeviceSyncModel` derives the surface once per change and runs one request at
a time (`runShared`); it is `nil` while the service is unavailable, and then
no view of `SharedUsageViews.swift` exists and the popover observes nothing
more (`offersSharedUsage`). `showsGroupTotals` alone says whether the figures
on show are the group's (`basis`); then the device list names who counted
them. A follower back on its own calculation (`fallbackReason`) keeps the row,
which then says why instead of when, and drops both. A question with no legal
answer reads as catching up until it has lasted `UsageRefreshPolicy.maximumRest`
(`SharedUsageQuestionClock`); then it joins the pending list without a button.
With the switch off, `machines` holds only what is still shared, by any Mac,
and the page offers to stop it and nothing else. A build that cannot update
itself (`AppUpdateController.isConfigured`) shows no "Check for updates" button.
`SharedUsageEndToEndTests` drives `DeviceSyncModel` over the real service and
a loopback Relay, which is why the test target links the app. A figure that cannot be read is a dash or
"Unavailable", never 0. In a debug build `VIBEBAR_DEMO_SHARED=<state>` lays an
invented state over a `VIBEBAR_DEMO_DEVICE_SYNC` scenario, and
`VIBEBAR_DEMO_RENDER=<dir>` writes these views as PNG files without opening a
window (`SharedUsageDemo`).

The second set of surfaces reads `DeviceSyncSurfaces` (Core, tested): Settings'
summary line and "What syncs" rows (`DeviceSyncRangeRow`), the compact indicator
(`DeviceSyncOverallStatus`) on the popover's Devices page and the Workbench
sidebar, remote session rows and their transcript pane (`DeviceSyncSessionChip`,
`DeviceSyncTranscriptState`, `RemoteSessionPane`), skill and AGENTS.md sync
states and choices (`DeviceSyncLibraryEntry`, `DeviceSyncSectionResolution`),
the activity list, a quota card's newer reading from another device
(`DeviceSyncQuotaOverlay`, display only; alerts and forecasts stay local) and
the Overview cost card's device scope (`OverviewDeviceBreakdown`, absent with a
single device). `DeviceSyncModel` derives the rows once per change. Peer text is
laid out with `Text(verbatim:)` after `DeviceSyncRemoteText.plain`.

Usage reader scope:

| Reader | Scope and reason |
| --- | --- |
| `UsageStatsViewModel`, `UsageDashboardAggregator`, `OverviewUsageMixCard`, `usage.*` | All devices by default. The selected scope governs usage, project/model/harness totals, heatmaps and exports. |
| `UsageDashboardAggregator` session rows, `SessionDetailStatsService`, `WorkbenchServices` | Local session IDs, statistics, tool activity and transcripts come from this Mac's session stores. |
| `sessions.*` | Local session index plus the independent device-sync index. Remote transcript requests are scoped to the originating device. |
| Shared quota forecast activity | Deduplicated all-device detail in UTC when usage sync is enabled. |
| `AppEnvironment` capacity and shared-quota product estimates, `quotaWindowUsage` | Local ledger only, because account attribution is to this Mac's subscription accounts. |
| `CostUsageService` ingestion, model-history backfill, repricing, retention and Claude request reconciliation | Local ledger only, to maintain locally derived scan data. |
| Popover overview | This Mac uses standalone cost snapshots for USD and ledger token headlines with the existing snapshot peak fallback. All devices uses independently published cost and ledger token days. |
| `cost.snapshot`, `cost.history` | All synchronized devices by default, with an optional device filter. |
| Mini window, menu bar and reset forecasts | Use the pre-device-sync cost snapshot inputs. Explicit quota synchronization remains independent. |
| `EInkUsageSource` and E-ink cost fallback | The E-ink publication scope excludes v2 device data. |
| `SyncUsagePublisher`, local identity projection, `DeviceSyncUsageService` device totals | Publish request detail, daily costs and independent ledger token days. Per-device totals use the shared projection. |

Library synchronization publishes each device's own `library` records.
`DeviceSyncLibraryService` exposes typed scope states, candidates, file
diffs, Markdown conflict sections, actions, and an injectable preview.
Skills, global instructions and settings are separately opt-in.
Existing groups add `library` and `quota-forecast` in the same roster update
as other missing collections. A disabled scope deletes this device's published records.
Skill removals publish markers. A Mac that already lacks the skill
acknowledges them automatically. A Mac with an eligible copy offers a
decision. Only an explicit choice to remove this Mac's copy invokes the
normal Skills uninstall, which takes a backup and then publishes this
Mac's removal marker.
[The library payload contract](docs/device-sync-library.md) specifies
archive bounds, version ancestry, and the settings allowlist.

The library uses the existing skill and Agent Library mutation boundaries.
A received skill is first validated, requires confirmation by name before
installation, and goes through `SkillsService` and `SkillSyncEngine`.
Replacing a skill takes the normal skill backup. A bounded metadata scan
reuses an unchanged archive. A received instruction edit is confined to
the canonical `~/.agents/AGENTS.md`, preserves local-only bytes,
and goes through `AgentLibraryService` with a revision receipt and the
normal backup. It leaves harness projections and project instructions
alone. Settings sync uses the shared settings lock and a one-key
compare-and-swap against the last observed local value. The activity,
undo receipts, and shared instruction history are in the sync database.

### Remote sync configuration and recovery

An absent `remote_core.json` means this Mac has no workspace binding.
A failed configuration read, an unavailable Core identity or Relay bearer,
and a ledger that cannot open for syncing have distinct states. Machines
stays in the popover and Remote settings surfaces the failure and the
explicit workspace-join flow.

Sync and its credential retries read the existing identity and bearer
non-interactively from the credential Vault. A read never creates a Core
identity. The refresh loop retries a blocked state (credentials,
configuration or ledger) after 5, 15, and 60 seconds, then every 5 minutes. It starts the
ordinary Relay cycle as soon as the binding opens successfully. Pairing
creates keys only through a user-initiated join or the initial manual
pairing step when no binding exists.

When sync is blocked, Machines can display existing history from a SQLite
read-only connection, with all rows marked stale and inclusion in live
totals unavailable. A readable binding scopes those rows to its workspace.
With an unreadable binding, existing workspace IDs come from the ledger
for historical display only. There is no ledger creation, migration,
cursor write, or Relay request on this fallback path.

### Quota alerts (system notifications)

Optional, off by default (`AppSettings.quotaAlerts.enabled`). Four kinds:
a window reaching a used-percent threshold (80 and 95 by default), a window
longer than a day renewing within N hours with at least M% unused (24 h /
50%), reset credits expiring within N hours (48 h), and a dollar balance at or
below an amount (OpenRouter, Ollama; off by default). The rules
live in `QuotaAlertEvaluator` (Core, pure, tested):

- **Evaluated in the `$lastSuccessByAccount` sink** of `AppEnvironment`, i.e.
  after a refresh lands — no timer, no request of its own. Evaluations are
  serialized on the store actor and coalesce.
- **Once per window cycle.** A mark remembers the reset it was said for
  (10-minute tolerance, because Codex quotes its reset from the read time); a
  new reset, or use falling back under the threshold, re-arms it. One read
  past two thresholds says only the higher.
- **Old numbers say nothing.** A reading kept through a failed refresh
  (`lastErrorByAccount` set) or older than two refresh intervals (at least 15
  minutes — the launch-time cache falls here) neither alerts nor clears.
  A window whose reset already passed, and a window that has not started,
  never trigger a threshold or a renewal reminder.
- **The first look is silent**, per (kind, account): switching alerts (or a
  kind) on, or adding an account, records what is already true without
  sending it. Switching alerts off forgets the record. A muted provider is
  still recorded, so unmuting is quiet.
- **Permission** is requested once, from the Settings switch
  (`QuotaAlertNotifier.requestAuthorizationIfNeeded`), never at launch.
  Reading the status never prompts. A refusal shows in Settings with a link to
  System Settings and is never asked again; a request that fails outright is
  shown as such rather than as "not asked".
- `UNUserNotificationCenter` is touched only from an `.app` bundle with a
  bundle identifier (`QuotaAlertNotifier.isAvailable`), never in demo mode,
  and never in mock mode. No entitlement is involved — local notifications
  need none — so `Resources/VibeBar.entitlements` stays an empty dict.
- **Content**: provider, window, numbers. Never an email, account id or
  token; when a tool has several accounts the masked `EmailMasker` label
  names one. In privacy mode a low-balance alert leaves out both amounts.
  The request identifier is a digest of the state key, not the key.
- Clicking a notification opens the popover.
- No outside push channel (Bark, Telegram, …) exists or should be added here.

### Not-started windows

Claude's and Codex's 5-hour and weekly windows begin at the account's first
request. `QuotaBucket.notStarted` marks one that has not begun, from
provider evidence only (`QuotaWindowStart`): Codex lists it at
`used_percent: 0` with `reset_after_seconds` equal to the window (or
`reset_at` a whole window after the read — a reset that slides with every
read); Claude sends the entry with no reset and zero use, or leaves the key
out, in which case `QuotaService` carries a headline window this account was
seen with, and whose reset has passed, forward as not started. Model-scoped
buckets and every other provider are never flagged. A not-started window
draws "Not started · starts on first use" where the countdown goes, has no
pace and no forecast (`UsagePace` / `QuotaPaceForecast` return nil), is left
out of Upcoming Resets, never triggers an alert, and carries
`notStarted: true` in MCP `quota.get`. `resetAt` keeps what the provider
reported; **every surface that draws a reset countdown or reset time reads
`QuotaBucket.countdownResetAt`** (nil for a window not started) — the cards
through `QuotaWindowStart.caption`, the mini window's layouts and canvas, the
Resets page and the compact rows through the App's `QuotaCountdownText`
(short "Not started"), menu-bar snapshots (reset fields and pace drop out),
and e-ink rows. A new countdown call site reads that property, never
`resetAt`. Vibe Bar never sends a request to start a window.

### Whole-window estimates

`QuotaCapacityEstimator` estimates what a whole window holds: the tokens and
API-list-price cost attributable to the quota pool, divided by the increase
in used percentage since the window started or last refilled.
`QuotaCapacityAttributionTable` maps buckets to their usage harnesses and,
for model-scoped Claude and AntiGravity buckets, model families.

An estimate is approximate. Provider shares are rounded, and logs may be
missing or copied between machines. Usage rows have no subscription account
field. For a full peer with provider usage, every quota record received since
counting began must name exactly one account of that provider, under the
portable tag bound to this reading. A matching record must already have been
held when counting began or before the peer's first use in the window.
A write-only probe may contribute when every active full device's current
quota record is known and together they identify just that portable account.
An estimate that counts a probe carries an unverified-writer flag. If any
contributing peer fails these checks, or the local reading has a device-local
tag, the estimate uses this device's usage. Revoked devices are excluded.
Overlapping local accounts withhold the estimate.

The ledger uses the existing sync index winner order for published event
copies and includes raw local detail that is absent from that projection.
Remote requests without portable identity and unsplittable aggregate buckets
are omitted. A lagging peer contributes only its available eligible detail.
The second containing the counting start is retained for compatibility with
the local ledger's start rule. The second containing a fractional cutoff is
excluded because its rows could have arrived after the quota reading.

A refill uses the same account and bucket's timeline, completed cycles and
credit events. A narrower compatible bracket replaces the encompassing drop,
and an exact credit inside that bracket begins counting at the receipt with a
zero baseline. A nonzero post-refill observation supplies the baseline when
counting begins at that observation. Brackets wider than 30 minutes and gaps
over 12 hours withhold the estimate. At least five percentage points of
increase are required, which limits integer quantization noise.

Capacity and product figures require a complete local scan and no pending
rollup rebuild. Later incomplete scans can retain a compatible previous
estimate. Erase revokes readiness. Capacity ledger queries run on the ledger
actor and are cached by account and bucket, counting start, reading cutoff,
receipt evidence and local and sync revisions, including identity backfill.
A local sum can be reused up to the next request. Results stay bound to their
source reading and account configuration. Cards format the caption in the
current locale when drawing. MCP also checks the returned quota reading.

### Session index refresh

The Sessions page draws its cached first page before loading the whole-index
harness and Auto Review counts. Reads go straight to the store through the
kit's nonisolated query methods, so provider discovery and source parsing can
be in progress at the same time.

`SessionIndexRefreshCoordinator` owns the index work for the process.
Sessions and Usage subscribe while visible. Scheduled passes, manual
refresh and MCP backfill share the same queue and the compactor's
maintenance gate. Launch parser preparation also uses the gate. Closing
the Workbench ends its subscriptions and sidecar work. A committed batch
advances the index generation when it changes indexed data.

After a short launch delay, the app joins as an independent consumer of
the coordinator's app-lifetime utility task, even with no pages open or
turn-end notifications enabled. It opens the shared store off the main
actor. Demo mode skips this and indexes only for a page on screen. Pages and notifications can
still start the existing loop earlier, and app termination stops it. The
loop checks recent indexed sources every two minutes and starts full
discovery when the last completed discovery is at least ten minutes old. The
directory walk runs separately from candidate processing. A batch may
check up to 512 sources and read up to 32 changed sources within a 16 MiB
estimated read budget and a 250 ms soft time budget checked between sources.
A source can use up to 9 MiB of the estimate. Ordinary Codex, Claude and Cowork JSONL can fit via
bounded metadata windows and the 8 MiB transcript head limit. Compressed
Codex rollouts use a decoded prefix under the same limit. Oversized
whole-file sources are picked up by a full refresh. Pending batches yield
between slices. Low Power Mode and serious or critical thermal pressure
pause periodic work while still allowing a visible page to request the
first batch of an empty cache. A busy maintenance gate defers every
bounded batch.

### 5.1 The local MCP server

Vibe Bar exposes its own data to the user's coding agents over MCP. Code
lives in `Sources/VibeBarCore/MCP/` (data-source protocol, tool catalog,
DTOs) over agent-session-kit's transports, plus
`Sources/VibeBarApp/MCPController.swift` (the `MCPDataSource`
implementation over `AppEnvironment`) and
`Sources/VibeBarApp/Views/MCPSettingsSection.swift`.

**Transport.** A Unix domain socket at `~/.vibebar/mcp.sock`, mode 0600
inside the 0700 `~/.vibebar/`, speaking newline-delimited JSON-RPC 2.0
(protocol version `2025-06-18`). **No TCP port and no token file**: the
filesystem is the whole authentication story, so there is no secret to
leak and nothing reachable off this Mac. A stale socket is unlinked at
start; `AppDelegate.applicationShouldTerminate` removes the live one, so
the socket exists exactly while the app does.

**The bridge.** The same binary run as `VibeBar --mcp-stdio` is a plain
stdio MCP server that pumps bytes between stdin/stdout and that socket
(through `MCPToolNameBridge`, which only re-encodes a strict client's requests
— see the two spellings below).
`AppDelegate.applicationDidFinishLaunching` handles the flag *before* any
UI exists — no status item, no `AppEnvironment`, no window — and the
process exits with the pump. Missing socket ⇒ exit 1 with
`Vibe Bar is not running (socket ~/.vibebar/mcp.sock not found). Launch
"Vibe Bar.app" first.` on stderr. `VIBEBAR_MCP_SOCKET` overrides the path;
it exists so tests (and a second build) can point at a temporary socket,
and it is documented rather than hidden for that reason.

**`quota.get` additions are optional fields, never changed meanings.** A
bucket carries `notStarted: true` only for a window that has not started, and
`capacityEstimate` (`tokens`, `costUSD`, `basis`, `windowStart`,
`unreliableReason`) only when `includeForecast` is set and the bucket is in
the attribution table; the default output of every other bucket is unchanged.

**Tools.** `quota.get`, `quota.refresh`, `usage.summary`, `usage.trend`,
`usage.requests`, `cost.snapshot`, `cost.history`, `sessions.search`,
`sessions.list`, `sessions.transcript`, `status.get`, `pricing.effective`,
`skills.install`, the memory tools (below), plus the
`vibebar://naming-spec` and `vibebar://tools` resources. The naming-spec
resource is **generated** from `ProviderHierarchyCatalog`, `ToolType` and
`HarnessCatalog` — never transcribe § 7.1 into it by hand, because a stale
spec teaches a model a label that no longer exists. `MCPResourceCatalogTests`
enforces that every harness, company and provider key appears, and that
`vibebar://tools` routes every tool in the catalog — a new tool that nobody
can find is a new tool nobody will call.

**Every tool has two spellings, and the dotted one is the default.**
Antigravity (the app and the `agy` CLI run one language server) names an MCP
tool `mcp_<server>_<tool>` and requires that whole name to match
`^[a-zA-Z0-9_-]{1,64}$` (`shared.ValidateToolName` in its `language_server`);
a tool that fails is listed struck through and can never be enabled. The MCP
specification allows a dot, so nothing else changes for other clients:
`MCPToolNaming` (`Sources/VibeBarCore/MCP/MCPToolNaming.swift`) maps every
catalogued and memory tool to an underscore spelling (`quota.get` ↔
`quota_get`, injective, `MCPToolNamingTests`). `tools/call` accepts either
spelling from anyone, always — permission rules, the skill, the xiaoq Node's
`memory.search` / `memory.read` / `memory.save` keep working. Which spelling a
client is *shown* is decided per request by `params._meta["vibebar/toolNames"]`
(`underscore`, otherwise dotted): it respells `tools/list` names and
descriptions, the `initialize` instructions, both `vibebar://` resources, and
JSON-RPC and `isError` messages, never a successful tool answer (that is data
— a transcript may quote `quota.get`). The socket server cannot tell
connections apart, so the tag travels in each request: `MCPToolNameBridge`
(what `--mcp-stdio` runs, in front of the package's `MCPStdioBridge`) watches
the client's `initialize` and tags every later request of a client in
`MCPToolNaming.strictClientNames` (`antigravity-client`, the `clientInfo.name`
Antigravity's MCP client sends). Every other client's lines pass byte for byte.
`--tool-names=underscore` beside `--mcp-stdio` forces the underscore spelling
for a strict client the bridge does not recognise (`--tool-names=dotted`
forces the default); the Library and the setup snippets never write it, so no
user config entry changes. A new tool must keep `mcp_vibebar_<underscore
name>` within 64 characters — the test checks it.

**Usage and cost devices.** `usage.summary`, `usage.trend`, `usage.requests`,
`cost.snapshot` and `cost.history` include all synchronized devices by
default. Their optional `devices` array accepts workspace device UUIDs and
`"local"`. Response `devices` identifies the selected scope when configured
or explicitly filtered. A synchronized request can carry `deviceId`.
Shared cost and token totals require acknowledged daily cost coverage.
Daily totals can carry unattributed tokens without a request-level split.
Local queries retain their original cost-history or request-ledger source,
and request cursors continue to address the detail ledger.

**The memory tools are their own surface.** `memory.context`,
`memory.search`, `memory.read`, `memory.review`, `memory.wrapup` (vault reads),
`memory.correction` (local sidecar) and `memory.save`,
`memory.verify`, `memory.supersede`, `memory.forget`, `memory.rehome`, `memory.tag` (write) live in
`Sources/VibeBarCore/Memory/MemoryMCPSurface.swift`, not in
`MCPToolCatalog`: `MCPServer.memory` is set by `MCPController` when the app
has a `MemoryController`, `tools/list` appends them, and `tools/call`
routes every `memory.*` name there. They answer compact text by default and
`format: "json"` on request (pretty JSON plus `structuredContent`). With no
usable vault every call is a tool error naming why (unbound, not
initialised, needs migration, paused). The write tools are always listed and
refuse while `AppSettings.memory.allowWriteTools` is off (default on), the
same pattern as `skills.install`. `initialize` appends the spec's § 8
guidance to `instructions` only while a vault is ready. A note's `author` is
the `initialize` `clientInfo.name` — but the socket transport gives
`MCPServer` no connection identity, so the name is used only while exactly
one distinct client name has connected since launch, otherwise `unknown`
(`MemoryMCPClientNames`). Descriptions stay under 500 characters
(`MemoryMCPSurfaceTests`). These tools are not yet listed in the
`vibebar://tools` routing guide.

**The session tools are the local session manager.** `sessions.search` finds
another agent's working session by what was said in it, `sessions.list` by
project or time, and `sessions.transcript` reads one. They share one filter
vocabulary with `usage.*` — `from`, `to`, `models`, `harnesses` — plus
`projectDir`, which is a case-insensitive **substring** of the working
directory because that is what `SessionIndexStore.summaryPage` implements in
SQL; a host-side prefix re-filter would leave the store's `totalCount`
describing a wider set than the rows returned. `to` and `models` are the two
the store cannot answer, so they run host-side over a bounded scan and the
count is withheld rather than misreported (`hasMore` stays truthful);
`SessionQueryFilter.isAnsweredEntirelyByTheIndex` is the one place that rule
lives. `sessions.list` still accepts its original `since` as an alias for
`from`.

**Codex Auto Review rows are never rows here, exactly as on the Sessions
page.** A guardian rollout belongs to the session it reviewed, and
`SessionVisibleRows` (Core) is the one listing and search rule both surfaces
call: `page` excludes those rows in SQL, so `totalCount` counts listed
sessions only, and `search` folds a hit inside a review onto the session it
reviewed. Such a hit carries `matchedReview` (`id`, `sessionId`,
`matchedSeq`) and no row `matchedSeq` of its own — the seq counts the
review's messages, and handing it out on the parent would send an agent to
the wrong place in the wrong file. A review whose session is no longer in the
index stands as a row of its own rather than vanishing; a review the kit
linked to itself (`isSelfLinkedReview`, Codex before 0.142) is dropped from
search until its re-read gives it a parent or makes it a session. `sessions.transcript`
does not merge reviews into the parent the way the Workbench viewer does:
each stays its own log, so every `seq` and `nextFrom` means one file. The
parent's response says how many it has in `autoReviewCount` and names the
oldest `SessionTranscriptResult.autoReviewListLimit` (50) in `autoReviews`;
an agent reads one by passing its `id` back. Both come from
`SessionReviewIndex`, the read-only per-parent view the Workbench uses, and
are omitted when a session has none.

`sessions.transcript` returns **bounded windows**, never a whole log. It goes
through `SessionIndexingBounds.readTranscriptWindow`, which is a wrapper
around the same `readTranscript` the Workbench viewer uses — one read path,
one cancellation story, one scratch sweep. There is no seek: a message index
cannot become a byte offset without parsing, because not every line of a
rollout produces a message. So the reader *escalates* — 1 MiB, then a limit
estimated from the bytes-per-message it just measured, up to
`agentTranscriptByteCeiling` (32 MiB) — and stops the moment it has the
requested window. Two consequences worth knowing: `totalMessageCount` is
absent whenever the read stopped short of the end (usually), and a window
that lies past the ceiling comes back empty with a `readCeiling` reason and
**no** cursor, so a model cannot loop on it. A search hit's `matchedSeq` is
always reachable, because the indexer only ever read the first
`SessionIndexExcerptPolicy.headParseByteLimit` (8 MiB) of the log — anything
findable is inside the window. Responses are capped by message count, by a
UTF-8 budget, and per message; every cap that bit is named in
`truncationReasons`.

**`find` jumps to a match.** `sessions.transcript` also takes `find` (and
`findAfter`): the window is centred on the first message containing that
text, exactly as if its index had been passed as `around` — every cap, cursor
and reason is the one `around` would produce, because
`SessionIndexingBounds.window` resolves the find and then slices the same way.
Precedence is `around` > `find` > `from`. Matching is `sessions.search`'s
(`TranscriptWindowRequest.firstFindMatch`: case-insensitive substring of the
trimmed query, CJK included), over the messages `roles` keeps. The search is
bounded by `TranscriptWindowRequest.findScanByteLimit`, which *is*
`SessionIndexExcerptPolicy.headParseByteLimit` (8 MiB): the read grows from
1 MiB towards that limit only until the text turns up, never towards the
32 MiB ceiling just to look. A match answers `findMatched: true` and
`matchedSeq`; a miss is an empty window with no cursor, `findMatched: false`
and a `notice` that says whether the whole log or only its indexed head was
searched. Both fields are absent when `find` was not used.

**`format: "text"` is a rendering, not a second implementation.** All three
session tools take it. `MCPSessionText` renders the very DTO the JSON mode
encodes, so both formats cover the same seqs and rows, and the text result
carries no `structuredContent` (that would spend the tokens it saves). A
transcript is `#<seq> <role> · <time>` blocks, tool calls on one `→ name(…)`
line, tool output cut to a short head, `<thinking>` blocks left out, a
`[…]` marker with the full size wherever anything was dropped, and a closing
`-- messages a–b of N · more: from=k` (or `· end`; `≥N` when the read stopped
short). `full: true` turns the shortening off and also lifts the per-message
clip in either format — the response byte budget still bounds it. Search and
list rows print a `provider:sessionId` id, which `SessionLocator.parse`
accepts.

**Descriptions stay short; edge cases live where they occur.** Every agent
session pays for the three session tools' descriptions, so each is capped at
`MCPToolCatalog.sessionDescriptionCharacterLimit` (500 characters,
`MCPSessionToolsTests`): what it answers, the usual call, the hand-off to the
other two. The rest lives in parameter descriptions, in a response's
`notice`, in the list DTO's `hint` (a review hit, an empty search with body
indexing off or a fresh session, a withheld `totalCount` — present only when
it applies), and in `vibebar://tools` plus the bundled skill. Add new guidance
there, not to the description.

Reads resolve **through the index**: the tool takes `id` or
`sessionId` + `provider`, never a path, so an agent can only open files Vibe
Bar already discovered under a provider's own roots. The parse runs on a held
detached task off both the main actor and the index actor.

Three refusals are deliberate, because a tool an agent calls in a loop must
never answer with silence or a stall. A store outside
`headTruncatableProviders` — Cursor, AntiGravity, Grok, Grok Bot — cannot be
bounded at all, so above the ceiling `readTranscriptWindow` throws
`TranscriptReadRefusal.wholeFileOnly` naming the size instead of parsing the
whole thing. A window whose cursor could not advance (the read never reached
it, or the role filter can never match) returns **no** cursor rather than one
that repeats the same page. And `sessions.search` applies its host-side
filters after the index's ranking cut, so when a page comes back short because
of that cut it says so in `notice` — an agent cannot otherwise tell "nothing
matches" from "the cut ate the matches".

The backfill for a never-built index lives behind one door
(`MCPController.readingSessions`) shared by all three reads, and that door asks
the store whether it has ever held a row. It must not infer it from a zero-row
result: an offset past the end, a filter that matches nothing and an unknown id
are all ordinary empty answers, and treating them as "unbuilt" turned each one
into a filesystem-wide sweep.

Claude rows carry the desktop app's title (`ClaudeSessionTitles.swift`), and
the sync that writes it normally runs after each index refresh. An install
that already has an index and is only read through MCP never refreshes, so
`AppEnvironment.startSessionIndexMaintenance` also runs
`ClaudeTitleSync.runAtLaunch` once, in a detached utility task in the same
post-launch idle slot as the compactor (60 s in, before it), behind
`SessionIndexMaintenanceGate`. It is a title rewrite only: no index file → it
returns without creating or opening one; no Claude rows → one read-only
`LIMIT 1` probe and no metadata scan; otherwise one desktop-metadata scan and
the same diff-only `UPDATE`. No transcript read, no cursor change, no refresh.
Failures return 0 silently.

**Privacy.** Everything is read-only except the refresh and import paths below, skill installation and the memory write
tools (gated as described above; they write only into the bound vault, § 7).
`quota.refresh`
is gated on `AppSettings.mcpServer.allowRefreshTools` and throttled to
one forced refresh per 20 s. The optional Cursor account-events probe and local history import in
`status.get` are also gated on `allowRefreshTools`. Either may contact Cursor
and display the macOS Keychain prompt. They share one in-flight slot and
use the same 20 s minimum between starts, including explicit retry
requests. `skills.install` is gated on
`AppSettings.mcpServer.allowSkillInstall` and parses its `source` into a `SkillInstallSource` (a
`SkillRepoRef` or an absolute local directory — a github.com URL is
folded into the former, never fetched as an arbitrary file) and hands it
to the app-wide `SkillsService`, so the § 7 write allowlist holds for
agents exactly as it does for the Workbench. That service lives on
`AppEnvironment` and is shared with the Skills page: two instances would
each read-modify-write `~/.vibebar/skills.json`. Credentials, cookies and
organization ids are never projected; emails go through `EmailMasker`;
`cost.*` respects
`AppSettings.costData.privacyModeEnabled` the way `CostUsageService` does.
When adding a tool, add its projection to `MCPDTOs.swift` rather than
encoding a Core type directly — the DTO layer is where "what may an agent
see" is decided, and the wire shape is camelCase, pinned by
`MCPDTOEncodingTests`.

## 6. Home Directory (and why we no longer sandbox)

Vibe Bar runs **unsandboxed**. Every Foundation home API returns the
real `/Users/<you>` directly. The earlier sandboxed builds had a
silent failure mode — `NSHomeDirectory()` and friends returned the
container path, the app would write to a shadow tree, and Codex /
Claude would show as logged out — that no longer applies once the
sandbox is off.

### 6.1 Why the sandbox is off

The misc-providers feature (see § 12 below) needs:

- to read other browsers' cookie SQLite databases from
  `~/Library/Application Support/...` and decrypt them via the
  Keychain "Chrome Safe Storage" entry;
- to read Cursor.app's `cursorAuth/accessToken` from `state.vscdb`
  in read-only mode for the explicit account-events diagnostic or history import. Only
  when SpaceXSI and agent refresh tools are enabled, Cost Privacy Mode
  is off, and the envelope and macOS ciphertext are recognized does
  the requested operation read the Keychain "Cursor Safe Storage" item. The password
  and plaintext token stay in memory. The app opens Cursor files and
  the Keychain item for reading. If the person chooses Always Allow,
  macOS updates the Keychain item's access control;
- to spawn `lsof -p <pid>` and parse another process's command line,
  so we can find the AntiGravity language-server port and CSRF token.

These capabilities are blocked by `com.apple.security.app-sandbox`
even with file-access exceptions; the Keychain is identity-scoped and
the process introspection requires entitlements Apple does not
publicly grant. Codexbar (the reference project) explicitly drops the
sandbox for the same reasons. Vibe Bar follows suit.

`Resources/VibeBar.entitlements` is therefore an empty `<dict/>`
plist. The trade-offs:

- **No Mac App Store distribution.** Vibe Bar is distributed through GitHub
  Releases and source builds, and was never on MAS, so this is a no-op.
- **Wider local file access.** Vibe Bar can technically read anything
  the user can read. The privacy rules (§ 8) and `SafeLog` /
  `EmailMasker` discipline still apply — *don't* abuse this. Browser
  cookies imported for OpenAI / Claude must be minimized to the smallest
  useful header and stored only in Keychain, never as new plaintext files
  in `~/.vibebar/`.
- **Re-enabling the sandbox is a one-PR change.** If a future
  requirement (e.g. someone wants a sandboxed fork for MAS) makes
  this worthwhile, restore the sandbox key + the four
  home-relative-path exceptions to `VibeBar.entitlements`, drop the
  misc-providers' browser-cookie and AntiGravity-probe paths, and
  re-introduce the regression checks below.

### 6.2 Why `RealHomeDirectory` still exists

`RealHomeDirectory` is the canonical entry point for any path under the
real user home — `~/.codex/`, `~/.claude/`, `~/.config/claude/`,
`~/.vibebar/`, `~/.gemini/`. Without the sandbox it is functionally
equivalent to `NSHomeDirectory()`, but keeping every call site routed
through one helper means re-enabling the sandbox later (or porting to a
sandboxed fork) does not require auditing every credential read again.

The standalone `VibeBarHook` uses `getpwuid(getuid())` to find the real
home independently of the invoking shell's HOME without linking Core or the session kit.

There are two of them, on purpose. agent-session-kit declares one and
`Sources/VibeBarCore/Utilities/RealHomeDirectory.swift` declares another
with the same name that **shadows** it: inside `VibeBarCore` the
module-local type wins, and `VibeBarApp` sees the `VibeBarCore` one
through the `@_exported import` in `Compat/AgentSessionKitReexport.swift`.
The shadow adds exactly one thing — a process-wide override that demo mode
(§ 6.5) sets once at launch — and otherwise returns the kit's answer byte
for byte. Two consequences:

- A file that imports `AgentSessionKit` directly *as well as*
  `VibeBarCore` sees both and must qualify (`VibeBarCore.RealHomeDirectory`);
  `Tests/VibeBarCoreTests/RealHomeDirectoryShadowTests.swift` is the
  example. Product code never needs the direct import.
- Kit APIs that default a `homeDirectory:` parameter to *the kit's*
  helper are not redirected by the override. Vibe Bar already passes
  `homeDirectory:` explicitly wherever it calls into the kit
  (`SessionProviderRegistry.standard(homeDirectory:)`,
  `SessionIndexService(homeDirectory:…)`, `SessionDeleter(homeDirectory:)`);
  keep doing that for any new kit call.

The empirical probe table that justified the helper originally is
preserved in case the sandbox returns:

| API                                                | Returned (sandboxed) | Returned (unsandboxed) |
| -------------------------------------------------- | -------------------- | ---------------------- |
| `NSHomeDirectory()`                                | container            | `/Users/<you>`         |
| `FileManager.default.homeDirectoryForCurrentUser`  | container            | `/Users/<you>`         |
| `URL.homeDirectory` (macOS 13+)                    | container            | `/Users/<you>`         |
| `NSHomeDirectoryForUser(NSUserName())`             | container            | `/Users/<you>`         |
| `ProcessInfo.processInfo.environment["HOME"]`      | container            | `/Users/<you>`         |
| `getpwuid(getuid()).pointee.pw_dir`                | `/Users/<you>` ✓     | `/Users/<you>` ✓       |

Only `getpwuid` was correct in both regimes; that is what
`RealHomeDirectory` uses. Do not "simplify" it to one of the others.

### 6.3 The rule

- Any path under the user's real home goes through
  `RealHomeDirectory`. Don't reach for `NSHomeDirectory()`,
  `FileManager.default.homeDirectoryForCurrentUser`,
  `NSHomeDirectoryForUser`, `URL.homeDirectory`, or
  `getenv("HOME")` in product code.
- Before you commit, grep:

  ```sh
  grep -rn 'NSHomeDirectory()\|homeDirectoryForCurrentUser\|URL\.homeDirectory\|NSHomeDirectoryForUser\|getenv("HOME")' Sources
  ```

  Every hit must either be inside `RealHomeDirectory` itself, an
  explicit "scratch lives in tmp" call site
  (`NSTemporaryDirectory()` is fine), or a `homeDirectory:` test
  parameter.
- After `./Scripts/build_app.sh release` and a real run, confirm the
  sandbox container is not being created:

  ```sh
  ls ~/Library/Containers/com.astroqore.VibeBar/Data/ 2>&1
  ```

  This should error with `No such file or directory`. If it exists,
  a previous sandboxed build left it behind — delete with
  `rm -rf ~/Library/Containers/com.astroqore.VibeBar/`.

### 6.4 `homeDirectory:` parameters in `CostUsageService` / `CostUsageScanner` / `CostUsageScanCache`

These exist for **test isolation only** — tests pass a synthetic
temp directory so fixtures land somewhere disposable. The default
value should still be the real-home helper, not `NSHomeDirectory()`.
Tests keep working because they pass an explicit value.

### 6.5 Demo mode and the README screenshots

Every image under `docs/screenshots/` is the real app launched in **demo
mode**: `VIBEBAR_DEMO_HOME=<dir>` (or `--demo-home <dir>`) redirects
`RealHomeDirectory` for the whole process to a synthetic home, and
`DemoMode.swift` (`Sources/VibeBarCore/Utilities/`) is the one switch every
gate reads. With it on:

- `AccountStore` takes its primary accounts from
  `<home>/.vibebar/demo_accounts.json` instead of probing credentials;
  misc instances still come from `settings.json`.
- `QuotaService.refresh` returns the cached snapshot and never calls an
  adapter; `CostUsageService.refreshAll` returns before scanning;
  `RemoteProbeService` reads `remote_core.json` and opens the ledger read-only
  without reading credentials or building a Relay client. `AppEnvironment`
  starts neither the quota scheduler, status polling, pricing loop,
  route-health probes nor any cookie import,
  and `AppUpdateController` leaves Sparkle unstarted. The MCP socket *is*
  created — inside the demo home.
- `KeychainStore` reports every item missing and swallows writes at its
  three primitives, so no surface can raise the login-keychain prompt.
- `DemoPresenter` (`Sources/VibeBarApp/Controllers/`) opens one surface
  (`VIBEBAR_DEMO_SURFACE=popover:<page>|mini:<mode>|workbench:<page>|settings:<section>|onboarding:<step>|studio:<page|mini|menuBar>`)
  on the sharpest display, behind it a flat full-screen backdrop, pinned to
  `VIBEBAR_DEMO_APPEARANCE=light|dark`, and prints the window frames on
  stdout for the capture script. The popover is anchored to the backdrop
  rather than the status item — the status item lives in the menu bar of
  whichever display the pointer last touched.

`VIBEBAR_DEMO_EXPANDED_SOURCES=<id>,<id>` opens those source rows of a
company's Settings page (`DisplayItemID` raw values), for a capture of their
controls.

`DemoMode.bootstrap` refuses a demo home that resolves to the real home,
so the live store can never be put into a mode that stops refreshing it.

To regenerate the screenshots:

```sh
./Scripts/build_app.sh release
./Scripts/demo_home.py                 # ~ → /tmp/vibebar-demo-home, redacted
./Scripts/capture_demo_screenshots.sh  # → docs/screenshots/, both appearances
```

`demo_home.py` copies one maintainer's live quota, forecast, cost and ledger
state and rewrites every identifier (the Codex account id becomes
`demo-codex`, machine aliases and workspace ids are replaced); it copies no
credential, cookie, transcript or `/Users/<name>` path, and fabricates the
sessions and skills. The output path is short on purpose: the MCP socket
inside it is bound by the 104-byte `sun_path` limit. Review every new
capture against § 8 before committing it — a screenshot is source content.

## 7. Code Conventions

- **UI fluency is a requirement, not a nice-to-have.** Vibe Bar is a
  glanceable utility that sits in the user's peripheral vision all day;
  a stuttering popover, settings page, or chart is a bug on the same
  level as a wrong number. Every change to an interactive surface must
  keep interaction paths free of main-thread stalls: no file I/O,
  scanning, or O(n·m) recomputation inside a SwiftUI `body` or a
  binding getter; expensive derivations are computed once per data
  change (cached, or moved into Core and memoized), not once per
  render; charts downsample before drawing (`ChartSeriesPlanning`
  exists for this); `TimelineView` timers stay scoped to visible leaf
  surfaces; and a settings write fans out to every `$settings`
  subscriber, so hot paths (drags, hovers, keystrokes) must debounce or
  bypass `AppSettings` (see the mini-window geometry rule in § 11).
  Before merging UI work, exercise the surface it touches — scroll it,
  drag it, hover it — and treat any visible hitch as a blocker, not a
  follow-up.

  The budgets that make "fluent" testable:

  | Metric | Target | Blocker |
  |--------|--------|---------|
  | Hitch rate during interaction (Instruments "Animation Hitches", ms of hitch per second while scrolling/dragging/hovering the surface) | < 5 ms/s | ≥ 10 ms/s |
  | Longest synchronous main-thread stall on an interaction path | ≤ 16 ms | ≥ 100 ms |
  | Popover open, click → first frame from cached data | ≤ 100 ms | ≥ 250 ms |
  | Workbench page switch / Settings section switch | ≤ 150 ms | ≥ 300 ms |
  | Chart first paint at the largest retained dataset (30 d × hourly) | ≤ 100 ms | ≥ 250 ms |
  | Hover / crosshair update on any chart | 1 frame (≤ 8.3 ms @ 120 Hz) | > 2 frames |
  | Marks actually drawn per chart after downsampling | ≤ ~1 000 | unbounded raw series |
  | Idle CPU, popover closed / mini windows open | < 0.5 % / < 2 % | sustained ≥ 5 % |
  | Sustained settings-file write rate from any interaction | ≤ 1/s (debounced) | per-tick writes |

  How to measure: demo mode (§ 6.5) makes every surface reproducible;
  profile it with Instruments — *Animation Hitches* for the hitch rate,
  *Time Profiler* for stalls — or, minimally, `sample VibeBar` during
  the jank and Activity Monitor for idle CPU. When a budget cannot be
  met, the PR says which one and why rather than shipping the hitch
  silently.
- **Swift package**, two targets: `VibeBarCore` (testable, pure) and
  `VibeBarApp` (AppKit/SwiftUI menu-bar app). Heavy logic lives in Core;
  UI glue in App.
- **No personal paths or IDs in source.** No `/Users/<name>`, no real
  org UUIDs, no real OAuth tokens, no real session cookies. Test
  fixtures use `/Users/example/...` and synthetic JWTs.
- **Don't write to `~/` directly from new code.** Storage paths go
  through `VibeBarLocalStore` and live under `~/.vibebar/`.
- **Privacy logging.** Never `print` raw tokens, cookies, JWT payloads,
  or email addresses. Use `SafeLog.sanitize` and `EmailMasker`. The app
  runs unsandboxed (see § 6) — that is *not* a license to read or write
  anything you feel like. Treat the user's filesystem with the same
  discipline a sandboxed app would: read only the credential / cookie /
  config files you actually need, never write outside `~/.vibebar/`,
  and never log raw secrets.
- **CLI credential write-back is a narrow exception to that write
  scope.** When Vibe Bar renews an expired CLI OAuth bearer it writes the
  result back to the file the CLI reads, because that file is the shared
  source of truth and a rotated refresh token held by only one client
  strands the other. Codex: `CodexOAuthTokenRefresher` →
  `CodexCredentialReader.saveOAuth` (`~/.codex/auth.json`). Grok:
  `GrokOAuthTokenRefresher` → `GrokCredentialsStore.writeRefreshed`
  (`~/.grok/auth.json`), which changes only the refreshed entry's `key`,
  `expires_at`, `refresh_token` (when rotated) and `last_refresh`, keeps
  every other field and entry, skips the write when the entry's refresh
  token changed underneath it, writes atomically, and leaves the file
  `0600`. A write failure is logged (sanitized) and never fails the
  quota fetch. No other code path writes a CLI credential file.
- **The Skills manager is a narrow, documented exception to that write
  scope.** It writes to `~/.agents/skills/`, the allowlisted app skills
  directories, and only the native per-skill user-config fields below. The
  managed harnesses are Codex (`~/.codex/skills`), Claude Code
  (`~/.claude/skills`), Gemini CLI (`~/.gemini/skills`), AntiGravity
  (`~/.gemini/config/skills`), Grok Build (`~/.grok/skills`), Cursor
  (`~/.cursor/skills`), Muse Code and Mistral Vibe. The last two have no
  projection directory: Muse keys each skill's switch by the path it
  discovered it at, so a copy in its own `~/.config/muse/skills` would be a
  second skill escaping that switch, and Mistral Vibe's `~/.vibe/skills` is
  the user's own; neither folder is a write root. Hermes and OpenCode roots remain in the allowlist only
  so old `skills.json` files can be decoded and safely cleaned up. ChatGPT
  Work, Claude Cowork, and Grok Bot do not expose an independent, stable local
  skill directory this feature can safely write, so no fake toggles are shown.
  Nothing else is touched, and never directly: every
  create, link, copy, and delete goes through `SkillSyncEngine` /
  `SkillsService`, which validate each directory name as a single safe
  path segment, refuse any resolved path outside those roots, require a
  `SKILL.md` before any sync, create missing ancestors one component at
  a time, never follow a symlink while deleting, and remove only
  symlinks that resolve back into the SSOT or copies whose recorded
  content hash still matches — so a folder the user authored or edited
  is left in place. An adopted *linked* skill (`SkillOrigin.linked`: a
  symlink in `~/.agents/skills` to a folder outside these roots, recorded
  with a `SkillLinkReceipt` of its target string, resolved directory, and
  that directory's device/inode) adds exactly one more removable entry —
  that link itself, removed with `unlink(2)` on Unlink and only while its
  target string still equals the receipt's. Every write on a linked skill
  first re-checks the receipt and is refused while it does not match; its
  projections are always symlinks to the shared path, never copies; and the
  linked folder is never written, hashed (`SkillDirectoryHasher` refuses a
  symlink root), or copied, except once by the explicit, confirmed Convert
  to Copy, bounded by the archive budget (`SkillLinkConversionBudget`).
  Unlink also returns the skill's native per-skill switches to their
  default through `SkillHarnessConfigManager` (except a name-keyed switch
  another skill on the Mac still answers to), and backs up the link's
  target string only. Vibe Bar reads `~/.agents/.skill-lock.json` for
  provenance and never writes it, and pre-uninstall snapshots stay under
  `~/.vibebar/skill_backups/`. Uninstall backs the shared folder up first,
  except when that folder is already gone (`Skill.sharedDirectoryMissing`):
  there is nothing to snapshot, so the row's leftover links into the shared
  root, Vibe Bar's unchanged copies and its registry record are removed
  without one (`UninstallResult.backupURL` is `nil`). The harness built-in folders listed in
  `SkillAppCatalog.builtInRelativePaths` (Codex `~/.codex/skills/.system`,
  Grok `~/.grok/bundled/skills`, Cursor `~/.cursor/skills-cursor`,
  Antigravity's two `builtin/skills` folders) are read by `SkillCopyScanner`
  to show every copy of a skill and are never written:
  `SkillAppCatalog.isWriteAllowed` refuses them even where one sits inside
  an allowlisted root. They take no part in sharing either: a built-in copy
  is never a source for `SkillsService.replaceSharedCopy` / `copyToShared`
  (`SkillError.builtInReadOnly`); only other harness-folder copies flow into
  the SSOT, backup first.
  The copies sheet's version list and file/line diff
  (`SkillVersionScanner`, `SkillContentDiff`) are read-only and read only
  inside `SkillReadScope` — the SSOT, the app skills folders, the built-in
  folders and `~/.vibebar/skill_backups/`, compared after resolving
  symlinks — so a skill entry linked anywhere else is labelled and never
  opened, and links *inside* a skill are shown as their target string,
  never followed.

  **Batch skill tidying** uses a read-only, cancellable off-actor plan and
  revalidates each confirmed path and strict fingerprint before applying.
  The comparison includes executable bits and hidden entries other than
  .DS_Store; the two-second inventory reuses cached fingerprints while tree
  metadata is unchanged. Keep Both records the exact copy/shared pair in
  `~/.vibebar/skill_tidy_keep_both.json` through `LastGoodStateFile`. Each batch
  journals originals before mutation under `~/.vibebar/skill_backups/tidy/<batchID>/`,
  using a same-volume rename where possible. Undo checks live output and
  restores its registry fields alongside the files. Ordinary backup listing
  and pruning exclude tidy batches. Tidy keeps the newest five and protects
  interrupted originals until recovery.

  Projection is not activation. Codex, Gemini CLI, Grok Build, Cursor, Muse
  Code and Mistral Vibe all discover `~/.agents/skills` directly; AntiGravity also discovers the Gemini
  CLI root. The visible page therefore derives separate projection, native,
  and effective states. It re-reads projections and these native user settings
  while open: Codex `~/.codex/config.toml` `[[skills.config]]`, Claude
  `~/.claude/settings.json.skillOverrides`, Gemini
  `~/.gemini/settings.json.skills`, Grok `~/.grok/config.toml [skills]`, and
  Muse Code `~/.config/muse/settings.json` `skills.activation.user` (keyed
  `$HOME/.agents/skills/<dir>/SKILL.md`, written under Muse's own
  `.settings.json.lock`, refused when `schema_version` is not 1), and Mistral
  Vibe `~/.vibe/config.toml` top-level `disabled_skills` (exact names written;
  a non-empty `enabled_skills` allow-list is read but never edited, and writes
  are refused while it exists). Devin reads skills only from a project's
  `.devin/skills/`, so it has no managed column.
  Native config patches must be UTF-8/JSON/TOML-safe, preserve unknown fields,
  back up the original under `~/.vibebar/skill_backups/harness-config/`, and
  fail closed on parse errors. Cursor and standalone AntiGravity expose no
  stable full-off field: removing one projection while another discovery root
  still reaches the skill must show `coupled`, never disabled. New code that
  needs a skills path or harness setting goes through `SkillSyncEngine`,
  `SkillHarnessConfigManager`, or `SkillsService`; do not add another write
  path.
  That includes the MCP surface: `skills.install` (§ 5.1) resolves its
  `source` to a repository ref or a local directory and then calls
  `SkillsService.install(from:enableFor:method:)`, which reuses the same
  discovery, SSOT copy, and materialization the Workbench uses. An agent
  can therefore reach no path a user could not, and the gate on it is a
  settings toggle, not a second implementation.
- **The memory engine is a narrow, documented exception to that write
  scope.** It writes into exactly one directory outside `~/.vibebar/`: the
  Obsidian vault the user bound on the Workbench Memory page, chosen only from
  Obsidian's own registry (`~/Library/Application Support/obsidian/obsidian.json`,
  read-only; under demo mode the registry and any bindable vault must lie
  inside the demo home). Every vault write goes through `MemoryVaultFiles`,
  and `MemoryWriteTarget` is the complete list of what may be written
  (`docs/memory-engine.md` § 11): a new note `notes/<yyyy>/<file>.md` or
  `<domain>/notes/<yyyy>/<file>.md`, or a new hub `hubs/<slug>.md` or
  `<domain>/hubs/<slug>.md` (`memory.save` with kind `hub`, refused when any
  note already has that basename), each created with
  `renamex_np(RENAME_EXCL)` so it can never replace a file; the lead
  paragraph of an existing hub directly under `hubs/` or `<domain>/hubs/`
  (`memory.save` with kind `hub` and `replaceLead`: only the text between its
  H1 and its marked block is replaced, the previous lead is appended under a
  closing `## History` section so nothing is lost, `updated` is the one
  front-matter key touched, and the same secret, marker and cross-domain
  guards as a save apply); front-matter keys of an existing note a tool
  call named (never in a cold folder or `_system/`), rewritten by changing
  only the named keys of the copy read just before the write; the marked
  block of a hub under `hubs/`, `<domain>/hubs/` or `user/preferences.md`,
  only where the markers already exist; `_system/BRIEF.md` and
  `<domain>/_BRIEF.md`; `_system/memory.json` (initialise, and the
  `generator` keys when a maintenance pass finds the vault unclaimed or
  settles two automatic claims a sync delay let through, or on a confirmed
  takeover — written only if the file is unchanged since it was read); and
  `_system/views/*.base` on initialise of an empty vault. Before any write
  every path component is checked: vault-relative, no `.`/`..`, no
  component starting with `.` (so `.obsidian/`, `.git/`, `.trash/` are never
  touched), no symbolic link anywhere on the way down or as the target, and
  the resolved parent inside the resolved vault root. Writes go to a
  `.vibebar-<uuid>.tmp` dot-file beside the target and are renamed into
  place. The engine never deletes or moves a note (forgetting sets `status:
  archived`), refuses text that looks like a credential before anything is
  stored (`MemorySecretScanner`), and is the single writer on this Mac
  (`MemoryEngine.serializedWrite`). Agents reach the write path only through
  the MCP write tools, on by default (`AppSettings.memory.allowWriteTools`);
  the brief and hub blocks are written only on the Mac named `generator` in
  `memory.json` and only while `AppSettings.memory.dailyBrief` is on.
  `usage.sqlite3` also holds the local `query_log` table for MCP search
  and context task retrieval. Writes are queued off the retrieval path.
  `MemorySecretScanner` checks the query before clipping it to 200
  characters. A credential match leaves the query field null. Retention is
  30 days and at most 5,000 rows. The tool-only query miss review requires
  explicit scope to show a segregated domain's events.
  `corrections.sqlite3` keeps agent-recorded user corrections in the local
  per-vault sidecar. The bridge session UUID or the client's thread/session
  ID keys the store. Context and recording resolve the cwd project domain.
  Wrapup and save use the same local rule, with an explicit scope taking
  precedence. Each session holds up to 50 active entries and expires after
  seven days without correction activity. Reads only update in-memory
  activity. Maintenance flushes it and removes expired rows using an index.
  `memory.correction` scans for credentials before writing, works with vault
  writes disabled, and neither changes the vault nor enters its sync.
  `MemoryWriteTests` covers each refusal. Segregated domains (the folders
  `memory.json` lists under `restricted`) are searched like any note with
  their domain in the trust tag, but the engine never writes a link,
  `entities` entry, merge or supersede across a domain boundary, a hub's
  block lists only its own domain, and `_system/BRIEF.md` carries no domain
  content. Links a caller writes (`[[…]]` or `[…](path.md)` in `text`,
  `why` or `evidence`) follow the same boundary: `memory.save`,
  `memory.supersede` and `memory.verify` refuse, naming the link, when one
  points into a domain the note is not in (`MemoryWriteSafetyTests`). A
  replacement is created as `candidate`, the old note (each old note, when
  `memory.supersede` merges several of one domain) marked `superseded`,
  then the replacement promoted, so a failed step never leaves two active
  notes; the answer is then `incomplete` and says what is on disk.


  **Upstream update checks** (`SkillsService+Updates.swift`) are read-only
  and reuse the same seam. *Network:* only on the user's **Check Updates**
  click, or — when the off-by-default `AppSettings.skillsPeriodicUpdateCheck`
  is on — at most once per 24 h plus up to 2 h of jitter, while the Mac is
  input-idle (`SkillPeriodicUpdateChecker`, driven by the app-wide
  `SkillUpdateCheckDriver`). Opening the Skills page never goes online. Per
  repository and branch it makes one unauthenticated
  `GET api.github.com/repos/{owner}/{repo}/commits/{branch}` with the
  `sha` media type and the previous ETag (a 304 costs no rate limit), and
  downloads the existing `SkillRepoFetcher` archive — same host allowlist,
  size cap, `SkillArchiveExtractor` path checks — only when the commit moved
  or was never recorded; one archive however many skills came from it. No
  token, cookie, path, user name or skill content is sent. A 403/429 rate
  limit stops every further request for the pass and backs off in memory
  until GitHub's reset (at most an hour); it never loops. A failure is
  `unavailable(…)` — unknown — and is never stored or shown as "no update".
  *Records:* each repository-backed row carries an optional `upstream`
  (`SkillUpstreamRecord`: repo path, commit from the archive's zip comment,
  hash of the upstream tree as installed) written at install and update;
  `skills.json` (schema 3) also keeps `updateCheckedAt`; schema 4 adds
  the companion receipt and `companionOptOuts` (below). This baseline is not
  `contentHash`, which moves on Accept Local Changes or a copy merge. Rows
  from before schema 3 are back-filled by a check only when provable (copy
  equals upstream, or the recorded `contentHash` equals upstream); otherwise
  they show `baselineUnknown` — neither an update nor an edit. *Updating*
  goes through `SkillsService.update(_:overwritingLocalChanges:)` only: it
  refuses (`localChangesWouldBeOverwritten`) a copy that differs from both
  upstream and its upstream baseline, or whose baseline is unknown, unless
  the user picks **Update Anyway**; every update backs up through
  `SkillBackupManager` first and re-materializes copy projections (links
  follow on their own). **Update All** takes only `updateAvailable` rows.
  Linked and source-less skills never take part. There is no automatic
  update and no MCP tool that checks or updates — with one exception, the
  companion skills below.

  **Companion skills** (`SkillsService+Companions.swift`) are the skills
  the app ships as `VibeBarCore` resources
  (`Sources/VibeBarCore/CompanionSkills/<name>/`, the only copy in the
  repository; `CompanionSkillCatalog` lists them and finds them in the
  embedded resource bundle before `Bundle.module`). Once per launch,
  detached at utility priority a few seconds after start-up and never in
  demo mode, `syncCompanionSkills()` makes sure each is in
  `~/.agents/skills/<name>/`. Its ownership receipt is the row's
  `companion` record in `skills.json` (schema 4): the
  `SkillDirectoryHasher` hash of the shared copy as Vibe Bar last wrote it
  from the bundle, which, unlike `contentHash`, Accept Local Changes does
  not move. A copy that still hashes to the receipt is replaced silently
  when the bundle differs; an edited copy is never written and is
  published as a `locallyModified` / `locallyModifiedWithUpdate` update
  state, so the page's update (`update(_:overwritingLocalChanges:)`, which
  routes companion rows to the bundle and backs up first) is the only way
  over it. A row or unmanaged folder Vibe Bar never wrote is taken over
  once, and only when both its directory name and its frontmatter `name`
  match: backed up through `SkillBackupManager` first, and a same-name real
  folder in a projection harness's own skills folder is backed up and
  replaced by a link in the same step. Anything else under the name — a
  link anywhere (Vibe Bar never writes through one), a different skill, a
  file — is left alone and logged. A newly owned companion skill is linked
  into Claude Code and AntiGravity only when their skills folder already
  exists; the harnesses that read `~/.agents/skills` need nothing, and
  native switches are never written. Nothing is read, backed up or written
  while a folder between the home directory and the target is a link
  (a linked `~/.agents` or `~/.claude` is left alone), and a same-name
  harness folder is backed up as itself, moved aside and put back if the
  link cannot be made. Uninstalling a companion skill records it in
  `companionOptOuts` before anything moves (after any running sync
  finishes); the sync then leaves it alone whatever its row state, and only
  an explicit user install or update ends the opt-out.
  Update checks judge companion rows against the bundle with no request.
- **The resource Library manages selected MCP entries and global instruction
  files through `AgentLibraryService`.** Its MCP write targets are
  `~/.codex/config.toml`, `~/.claude.json`, `~/.cursor/mcp.json`,
  `~/.gemini/settings.json`, `~/.grok/config.toml`, Antigravity's
  `~/.gemini/config/mcp_config.json` (shared by the app and the `agy` CLI;
  the legacy `~/.gemini/antigravity/mcp_config.json` is neither read nor
  written), Mistral Vibe's `~/.vibe/config.toml` (`[[mcp_servers]]` array
  tables, edited element by element) and Muse Code's
  `~/.config/muse/settings.json` (`mcpServers`). Instruction targets are
  `~/.agents/AGENTS.md`, `~/.codex/AGENTS.md`, `~/.claude/CLAUDE.md`,
  `~/.grok/AGENTS.md`, `~/.vibe/AGENTS.md` and `~/.gemini/GEMINI.md`,
  which Gemini CLI and Antigravity both read — one file, one row, one
  receipt; Codex's override is inspected to explain precedence.
  Antigravity also reads `~/.gemini/config/GEMINI.md` and
  `~/.gemini/config/AGENTS.md` (and loads locations that resolve to one
  file once). The Library writes those two only as **links to the shared
  `~/.agents/AGENTS.md`**, and only while the Gemini CLI row itself leads
  there (a link Vibe Bar or the user made): never a copy, so the rules
  cannot load twice. A missing location becomes that link only when
  `~/.gemini/config/` already exists (the folder is never created); a
  regular file holding exactly the shared text becomes the link after a
  backup; a regular file with other text or a link elsewhere is left and
  reported (`sameNameConflict`). Ownership is kept per location in
  `~/.vibebar/agent_library/instruction_aliases.json`, apart from
  `projections.json`; a link is removed (restoring its backup) only while it
  is still exactly the link the receipt names, when the Gemini CLI row is
  withdrawn or no longer leads to the shared file. While `GEMINI.md` is a
  regular file, managed blocks and edits stay in that one file and the two
  locations are not touched. `reconcileDeliveries()` — called by the
  Workbench each time a Library page (MCP or AGENTS.md) appears — adds the
  links for an installation that already shares instructions and removes
  Vibe Bar's own once the host stops sharing. Grok Build
  also reads `~/.claude/CLAUDE.md` while its `compat.claude.agents` is on
  (the default); the page says so and never changes that switch. Every
  write of Vibe's `config.toml` takes Vibe's own `flock` on
  `~/.vibe/locks/config/<32 hex of SHA-256(resolved path)>.lock`
  (`VibeConfigLock`), creating that lock file the way Vibe does when the
  `locks/config` folder exists and doing nothing when it does not. Every write
  of `~/.claude.json` (edit, share, withdraw, backup restore) takes Claude
  Code's own config lock — the `~/.claude.json.lock` directory, see
  `ClaudeConfigLock` — and does its final re-read, revision check and rename
  while holding it; a lock held past five seconds fails the write as
  `targetBusy` rather than writing anyway. The Library inventories these locations
  without writing them. Explicit edits and selected-target sharing re-read
  revisions, preserve unrelated configuration, and make private backups under
  `~/.vibebar/agent_library/`. Every such write changes only the entry it
  means to change and never re-serialises the file: JSON targets and hook
  files go through `AgentLibraryJSONText`, which edits the original text
  (other members, key order, indentation, number and string spellings,
  comments where Gemini CLI reads them, BOM, CRLF and a missing final
  newline stay; an equal value writes nothing; add-then-remove restores the
  bytes; the result must decode to exactly the intended document), and TOML
  targets through `AgentLibraryTOML`, which edits only the touched lines and
  adds new keys and tables the way the agent writes them (bare keys, its key
  order, `[…env]` sub-tables). Only keys the target needs are added (no
  `type` for a Claude stdio entry, no Muse stdio `transport`, no empty
  `args`). MCP discovery and sharing do not start servers
  or make network requests. Inventory excludes credential values; only an
  explicit single-server edit reads the editable definition into the form.
  A shared MCP target is updated only while its content still matches the
  Library's ownership receipt. Sharing changes as little as the target
  needs: references to environment variables in headers (remote) and `env`
  (command) are carried in each agent's own spelling
  (`AgentMCPReferences`) — `${NAME}` / `${NAME:-default}` for Claude Code,
  Grok Build, Gemini CLI and Muse Code, `${env:NAME}` for Cursor, and for
  Codex `bearer_token_env_var` (`Authorization: Bearer ${NAME}`),
  `env_http_headers` (a header that is one whole `${NAME}`) and `env_vars`
  (`NAME: ${NAME}`). A reference a target cannot read (Antigravity and
  Mistral Vibe expand none; Codex takes only those three shapes; Cursor has
  no default form) refuses that share as `unsupportedReference`: the
  literal `${…}` is never written there and no variable's value is ever
  read or written — only names move. A value whose meaning the target
  already holds keeps the target's own spelling, and `${…}` text that a
  target sends as written (Codex `http_headers`/`env`, Antigravity, Vibe)
  is a literal, not a reference, and stays one on every target: written
  unchanged where the target also sends it as written, escaped as `$$` for
  Muse, refused for agents that would expand it. A copy an earlier version wrote
  verbatim is not the same definition; `reconcileDeliveries()` shares such
  a copy again, converted, where the receipt says Vibe Bar owns it, and
  only reports it (with the server's name) where it does not. Instruction links are removed only with a
  matching receipt, restoring the previous file. Foreign links and conflicting
  definitions remain under their existing owner: an instruction link the user
  made is recognised and shown as shared (`sharesCanonical`, by path identity,
  without reading through it) but never removed by the Library. In the
  Workbench, Skills, MCP servers and AGENTS.md are three sidebar rows under a
  Library heading; MCP and AGENTS.md share one `AgentLibraryManagerModel` in
  `WorkbenchServices`, and their per-harness share circles reuse the Skills
  `HarnessToggleCircle`. See
  `docs/agent-library-core.md` for the precise format and path boundaries.

  The Library also keeps **subagents and slash commands**, and that adds
  write paths of its own — these and no others, only through
  `AgentLibraryService` (`shareResource`, `saveResource`,
  `withdrawResource`, `deleteResource`, `restoreBackup`): one file directly
  inside `~/.claude/agents/` (`.md`), `~/.codex/agents/` (`.toml`),
  `~/.grok/agents/` (`.md`), `~/.claude/commands/` (`.md`) or
  `~/.cursor/commands/` (`.md`), named by
  `AgentResourceFormatter.validName` (lowercase letters, digits, `-`, `_`,
  at most 64 characters, no dot, slash or hidden file) with that folder's
  fixed extension. `AgentLibraryFiles.isAllowed` adds exactly that
  folder-plus-name rule to the fixed MCP/instruction catalog, whose own
  allowlist is unchanged; a resource file or folder reached through a link
  is refused, never followed. The canonical definitions live in Vibe Bar's
  own `~/.vibebar/agent_library/resources.json`, ownership receipts (kind,
  agent, name, SHA-256 of the bytes written) in
  `resource_projections.json` beside it. A file is rewritten or removed only
  while its bytes still equal its receipt, after a private backup; a file of
  the same name the Library did not write is never touched, and one the user
  changed is theirs from then on. Adopt records an agent's existing file as a
  definition and hands that file to the Library without writing it. Only
  `name`, `description` and the prompt body are converted between agents;
  every other native key stays with the agent it came from and the page says
  which fields a copy will not carry. Cursor's and Gemini CLI's user-level
  subagent folders, Gemini CLI's commands and Antigravity are not written:
  they could not be confirmed against the installed agents. Codex's retired
  `~/.codex/prompts/` is listed read-only. In the Workbench these share one
  sidebar row, *Agents & commands* (`LibraryResourcesPage`); its strings are
  the catalogue's `workbench.library.*` keys.

  **Hooks** run shell commands an agent starts on its own, so their write
  path is the narrowest in the Library. The only files are
  `~/.claude/settings.json`, `~/.codex/hooks.json` and `~/.cursor/hooks.json`
  (`AgentHookFormat.writable`), each allowlisted as its own only
  destination — a link standing in for one is refused, never followed — and
  written only through `AgentLibraryService.applyHookPlan`. Definitions
  (name, a portable event `turn-end` / `before-tool` / `after-tool` /
  `prompt` / `session-start` or one agent's own event, an optional matcher
  for own events only, command, timeout) live in
  `~/.vibebar/agent_library/hooks.json`; receipts (agent, name, native event,
  SHA-256 of the entry as written) in `hook_projections.json`. Saving a
  definition writes no agent file. A share or a withdrawal is first planned
  (`planHookShare` / `planHookWithdrawal`) and the UI shows, for every
  agent, the full raw command, event, matcher, timeout and file path; only
  the user's click on that sheet applies it, and `applyHookPlan` re-plans
  from the files as they are and refuses the whole plan
  (`confirmationMismatch`) on any difference. There is no standing
  permission for ordinary library definitions and no MCP tool that writes a hook.

  The built-in Grok Build desktop usage hook is a machine-local use of
  this same write path. Offer once with SpaceXSI visible and Grok desktop installed.
  After confirmation, project one Cursor `stop` command (the shell-quoted
  `Contents/MacOS/VibeBarHook` executable plus `--cursor-hook`, timeout one second) into
  `~/.cursor/hooks.json`. Derive the definition locally, keep its receipt
  as `vibebar-grok-desktop-usage`, and use `applyHookPlan` with the same
  backup and revision checks for consented automatic relocation and withdrawal on
  disable. Match a unique event and entry fingerprint across unrelated edits.
  Confirm reuse before recording an existing command. Preserve duplicates and
  the receipt on ambiguity. Never recreate or overwrite a changed entry. Leave
  `~/.grok/config.toml` alone. The AppKit-free receiver checks
  `grokDesktopHookEnabled` and cost privacy, accepts completed headless stops and returns
  `{}` even on error. Keep only counts, model identifiers, conversation
  and generation IDs, status, loop count, event, headless marker and receipt time in
  `~/.vibebar/grok_desktop.sqlite3` (0600). VibeBarLocalKit shares the
  receiver and SQLite primitives between Core and the signed helper. Use
  `python3 Scripts/measure_grok_hook.py` after a debug build to time both.
  Pass `".build/Vibe Bar.app/Contents/MacOS/VibeBarHook"` as the argument
  to measure the packaged executable with an empty object.
  Upsert by session and generation (32,768 SQLite rows). When SQLite or
  maintenance is busy, sync a unique envelope and publish it by atomic
  rename. Maintenance imports those envelopes and legacy reserve slots.
  A per-envelope lock protects a live writer's staging file. Scan in
  256-row pages and acknowledge unchanged revisions after ledger commit.

  The app and receiver open the same store root via RealHomeDirectory and
  getpwuid respectively. A shared lock on `grok_desktop.consent` covers
  receiver writes, scanner reads and ledger commits. Collection requires a
  valid consent generation, readable settings allowing the operation and
  confirmed absence of `grok_desktop.private`. An older store bootstraps a
  generation from readable, non-private settings. The Privacy Mode toggle
  revokes the generation and publishes the marker before saving settings.
  Failed marker writes leave the generation invalid. If both durable
  writes fail, retain an exclusive kernel lock where possible, keep the
  app private and surface the existing cost-data error. Crash recovery
  depends on a durable revocation or marker.

  A saved privacy setting pauses collection. Startup retries discard with a
  verified marker and matching authority, and can publish a cleanup ticket
  after verifying a durable revocation. Unreadable state pauses collection
  until the next successful read. Only an explicit resume that owns the
  current marker ticket can release it after erasing the inbox and accounting
  stores and persisting privacy off. Resume rotates the generation before
  removing the marker.
  A stale settings file or page cannot reopen collection or commit a
  pre-discard turn. The inbox maintenance lock is independent of consent.

  Resolve sealed headless stops against daemon directory names for up to
  seven days, including expiry scans after disable. Persist drain-pending
  to stop new producers, then drain verified stops before disabling. The
  final drain checks that producers with earlier consent have finished.
  On receipt days max-merge CLI tokens and cost separately, replacing only
  the saved desktop share, even when the new share is zero and the daily
  series omits that day.
  Import complete interrupted writes and quarantine up
  to three damaged inboxes. Log only recovery and expiry counts. Prefer CLI turns with
  committed ledger evidence. Preserve ambiguous hook copies and receipts.
  Never log stdin. The Grok scanner owns desktop generations separately
  from CLI sessions under the same Grok Build harness.

  Only the entry the Library
  wrote is added, replaced in place or removed; the user's entries and every
  other key stay, and an entry no longer equal to its receipt is the user's
  and is never touched — withdrawing it only drops the receipt (`release`),
  so the definition can then be deleted. A portable event maps to each agent's own name or is
  refused — never approximated (table in `docs/agent-library-core.md`).
  Codex runs a hook only after the user trusts it in Codex (its
  `[hooks.state."<file>:<event>:<group>:<handler>"]` tables in
  `config.toml`); the Library never writes that table, shows *waiting for
  your approval in Codex* until a record exists, and says Codex re-checks
  it. Every `~/.claude/settings.json` write takes Claude Code's settings lock
  (`<path>.lock`, proper-lockfile, the same `ClaudeConfigLock`). A whole-file
  backup restore withdraws every hook receipt for that agent. The command
  text is never logged; inventories show it through `redactHookText`, and
  the confirmation sheet is the one place it appears raw.

  **Managed blocks** let a feature keep one marked section inside an
  instruction file the rest of which stays the user's:
  `upsertManagedBlock` / `removeManagedBlock(file:id:…)` on the same
  instruction targets, between `<!-- vibebar:begin <id> -->` and
  `<!-- vibebar:end <id> -->` lines. Content lines that look like a marker
  are escaped; broken, repeated or nested markers refuse the write
  (`corruptMarkers`). Receipts (`managed_blocks.json`) hold the file, id and
  body fingerprint; a block the user edited or wrote is theirs. A file that
  links to the shared source is written through — the page lists every
  agent that reads it — and the link is never replaced. No caller uses this
  yet beyond the manual block editor on the Instructions page.

  **What agents load on their own** — bundled skill folders and the skills
  and MCP servers their plugins bring (Claude Code
  `~/.claude/plugins/installed_plugins.json`, Codex
  `~/.codex/plugins/cache/…/.codex-plugin/plugin.json`, Antigravity
  `~/.gemini/config/plugins/<dir>/` and its `builtin/` folders) — is a
  separate read-only inventory, `agentProvidedInventory()`. Its rows carry
  only names, descriptions, transport kinds, origin and paths; no header,
  env, URL or token value is kept; nothing is started. They never appear in
  a share circle, and no write path accepts them: none of those files is in
  any allowlist. Antigravity's two `builtin/skills` folders are also listed
  as built-ins by the Skills page (`SkillAppCatalog.builtInRelativePaths`).
  Built-in rows of every harness are reveal-only: `SkillsService` refuses a
  built-in as the source of a copy into, or over, the shared library
  (`SkillError.builtInReadOnly`).

  Shared skills discovered on disk are a separate, read-only inventory.
  Valid external links expose their logical path, resolved source, metadata,
  and preview; discovery never adopts them and never creates a projection.
  Only an explicit user action does: adopting a link (from its row or Import
  Existing) writes nothing but its `skills.json` record and receipt, and a
  projection appears only when the user switches a harness on — always a
  symlink to `~/.agents/skills/<name>`, written only inside the allowlisted
  roots above. An adopted link whose receipt no longer matches (re-pointed,
  broken, replaced, removed) drops back to this read-only list until the user
  re-confirms or unlinks it. The external folder is never written, never
  recursively hashed or copied, and never read by the copies sheet
  (`SkillReadScope` still refuses it), unless the user explicitly converts
  the skill to a copy. Managed skill mutations retain the Skills manager's
  allowlist and ownership checks above.
- **Session conversion is a narrow, documented exception to that write
  scope.** On the Sessions page the user may explicitly convert one Claude
  Code session into a new Codex session, or one Codex session into a new
  Claude Code session (row or conversation More menu → Convert → confirm).
  It is the only path that *creates* a file in an agent's own session store,
  and it goes through `SessionConverter`
  (`Sources/VibeBarCore/SessionWorkbench/`) and nothing else, on these
  terms: the source is verified the way `SessionDeleter` verifies a target
  (canonicalized and strictly below its adapter's roots, not a symlink,
  re-parsed to the session id the row named) and is only ever read; the new
  file lands strictly below the target harness's own root —
  `~/.claude/projects/<project-folder>/<new-uuid>.jsonl` or
  `~/.codex/sessions/<yyyy>/<MM>/<dd>/rollout-<stamp>-<new-uuidv7>.jsonl` —
  which must already exist (a harness never run here is refused, not
  created); every directory walked or created on the way must be a real
  directory, never a symlink; the session id is freshly generated; the file
  is written to a hidden temporary sibling (`O_EXCL | O_NOFOLLOW`, `0600`),
  `fsync`ed, and moved into place with `renamex_np(…, RENAME_EXCL)`, so an
  existing file is never replaced, modified or appended to; and the new file
  must read back through the kit adapter as the new id, or it is unlinked
  again. The only other file it reads is `~/.codex/config.toml`'s top-level
  `model_provider` (Codex refuses to resume a thread saved under another
  provider). What carries over: user and assistant text, pasted images,
  the working directory and timestamps; shell calls become the target's own
  shell tool call with their output (Claude Code `Bash` ⇄ Codex
  `exec_command`), a failed result staying failed (`is_error` ⇄ Codex's
  `Exit code: N` / `Command failed` output); every other tool call — and a
  user's own `!` shell command — becomes a text summary marked
  `[Converted tool call: …]`; thinking / reasoning blocks, signatures,
  encrypted content, developer instructions and injected harness context are
  not carried. Injected context is recognised by structure only: a known
  wrapper that is the whole message (Codex) or a known block on its own lines
  (Claude Code's `<system-reminder>`, `<task-notification>`), so a tag the
  user merely types stays part of their message. The result dialog states how many of each. The work runs off
  the main actor.
- **Device sync sends encrypted device presence and enabled data ranges to the workspace Relay.**
  Membership is off by default. The encrypted records can carry usage,
  quota snapshots keyed by a workspace HMAC, opt-in balance, grant, spend,
  reset-credit and bucket amounts, recent session metadata,
  opt-in transcript excerpts and fetch requests, and eligible skill
  bundles, shared global instruction sections and allowlisted preferences.
  An excluded session directory withholds the whole session. Provider
  credentials, private keys and raw logs stay on the device. The Relay
  sees transport metadata and authenticates devices with scoped bearers.
  Received library changes use the existing Skills manager, Agent Library
  and shared settings write contracts. Library state lives under
  `~/.vibebar/sync/`. Privacy Mode and demo mode pause syncing. A quota
  amounts withdrawal can run once during a privacy pause. Amounts stay out
  of sync logs, diagnostics and remote MCP quota output.
- **Creating a group on the Vibe Bar relay talks to its control plane.**
  It is the one device sync path that reaches a server other than the
  workspace Relay, so its terms are as narrow as the model layer's and none
  of them is optional (`docs/device-sync-official-relay.md`).
  - *One code path.* `ControlPlaneClient`
    (`Sources/VibeBarCore/DeviceSync/OfficialRelay/`) is the only thing that
    sends a request to a control plane, reached through `ControlPlaneAccount`
    (sign-in, sign-out) and `OfficialRelayProvisioner` (bootstrap), both
    driven only by `DeviceSyncModel`'s `.official*` actions from the first-Mac
    sheet and the Settings sign-out row. `RelayRegionLatency.healthProbe` is
    the only other new request: `GET /health` at each relay origin the
    control plane listed, timed to the status line with the body never read
    (`bytes(for:)`, task cancelled). The GitHub page opens in the App's
    `ControlPlaneWebAuthenticator` (`ASWebAuthenticationSession`,
    `prefersEphemeralWebBrowserSession`, callback `vibebar://auth/callback`
    intercepted by the session, no URL scheme registered).
  - *Off by default.* Nothing is sent until the person picks **Use the Vibe
    Bar relay** and presses **Sign In with GitHub**; a sign-in kept from an
    earlier press lets the sheet list and time regions on its own, and
    nothing else. Demo mode sends nothing and reads no token. Joining with a
    code, recovery and the self-hosted path never touch a control plane, and
    syncing never uses the platform token.
  - *What is sent, and where.* Only to the control plane the person chose:
    `https://vibebar.aqor.io` by default, or an origin typed under **Use a
    different control center**, which `ControlPlaneOrigin` accepts only as a
    bare `https` origin — no user name, password, path, query or fragment
    (`http://127.0.0.1:<port>` in tests only). Sign-in sends the PKCE
    challenge, then the one-time code with its verifier; the GitHub token
    stays with the control plane. Bootstrap sends the platform token, this
    Mac's signing and agreement public keys, the region id and a random
    request id, and `new: true` only when the person chose to create another
    group — never a device name, usage, a private key or the recovery key,
    which is confirmed saved before the request. A relay address the control
    plane returns must still pass `SyncRelayOrigin` (the control plane names
    the relay; it is not compared with the listed region). No redirect is followed,
    no cookie is stored or sent, nothing is cached, answers are cut off at
    `ControlPlaneClient.maximumBody`, at most
    `ControlPlaneClient.maximumRegions` regions are read, and the
    `User-Agent` is the bare `VibeBar`. One shared `URLSession` serves every
    control-plane request and another every `/health` timing. Retries keep
    one request id per creation (`OfficialRelayBootstrapAttempt`): lost
    answers, 503 with or without `Retry-After`, dropped connections and
    `409 token_conflict` retry with it, never sooner than `Retry-After` asked
    (`notBefore`, which the person's Retry waits out too, kept whole up to a
    one-day sanity ceiling, `ControlPlaneClient.maximumRetryAfter`) and
    automatically only when that is at most a minute; only an explicit
    choice after `503 pending_reconciliation` or `409 workspace_exists` makes
    a new one. After `409 region_mismatch` naming a node the list does not
    offer, the same id goes out without a region. The attempt and an issued
    relay credential belong to the sign-in that asked
    (`OfficialRelayCreation`): sign-out, or a sign-in as another account or
    at another control plane, forgets both. The unfinished attempt — request
    id, `new`, the node the server bound it to, the server's retry deadline
    as wall-clock Unix seconds (`not_before`, optional so older records still
    decode), its owner (control-plane origin and account id) and, once the
    credential is issued, the group it was issued for (`workspace`, optional
    likewise), no secret —
    also outlives a closed sheet as `OfficialRelayPendingCreation` inside that
    control plane's existing vault entry (`ControlPlaneSession.pendingCreation`,
    written off the main actor only while the same sign-in is stored, before
    the first request with the id, and again, best effort, whenever an
    automatic retry's `Retry-After` moves the deadline, before its sleep, so
    a cancelled sleep keeps it). That first write fails closed
    (`OfficialRelayProvisioner.provision(keeping:in:…)`): a vault that
    refuses sends nothing and reports `ControlPlaneError.keychain`, keeping
    the attempt in memory so Create retries the write, and a stored sign-in
    that is no longer this token sends nothing and asks to sign in. A
    reopened sheet of the same owner resends that id with its new keys, not
    before the restored deadline (a past one is no wait, one beyond
    `maximumRetryAfter` from now is clamped to it). It is removed when the roster is published — by the
    sheet that created the group, or by `DeviceSyncModel.settleFinishing`
    once this Mac is a member of the group the record names, for a creation
    the engine finished later, and again (`ControlPlaneAccount.forgetCreation`)
    before leaving a group whose roster went out, so a removal the vault
    refused earlier cannot be resumed by the next creation — replaced by a new
    attempt the person chose, and deleted with the token on sign-out or a
    `401`; another account or control plane never resumes it. A credential
    the control plane re-issued before genesis replaces the stored relay
    bearer for the same workspace, device and relay before the roster is
    published (`DeviceSyncEngine.bootstrap`).
  - *Keys.* The platform token lives in the credential vault behind
    `ControlPlaneCredentialStore` (service `com.astroqore.VibeBar.control-plane`,
    account = the control-plane origin, so one control plane's token is never
    offered to another). It is read for each request, never copied into
    `AppSettings`, written under `~/.vibebar/`, logged, put in a URL or
    carried by an error, and every vault read or delete runs off the main
    actor. A `401` deletes it; **Sign Out** deletes it whatever the state of
    syncing (Privacy Mode included, where Settings still shows the account
    row) and, outside Privacy Mode, first posts `/api/v1/auth/logout`; a
    vault that refuses the delete leaves the account on show with the
    generic failure. A sign-in at another control plane deletes the previous
    one's vault entry first, awaited (`ControlPlaneAccount.forgetLocally`),
    then revokes the token it held there outside Privacy Mode, best effort
    and in the background, without touching the vault again
    (`ControlPlaneAccount.revoke`).
    The relay bearer the bootstrap returns goes straight into the existing
    `device-sync-v2` identity through `DeviceSyncEngine.bootstrapAndStart`,
    which treats `403 workspace_suspended` while publishing roster version 1
    as the ordinary suspended state and finishes the group once it resumes.
    Any other failure after the credential and the signed roster were stored
    (an unreachable relay, say) is no reason to ask again either: the model
    finds the stored creation (`DeviceSyncEngine.unfinishedBootstrap`,
    decided by `DeviceSyncFirstMacStart`) after that failure, at launch and
    when the first-Mac sheet opens, starts the engine so its loop publishes
    the stored roster, and the sheet shows the group being finished instead
    of making new keys or another recovery key — for the self-hosted path
    too. Leaving abandons a stored creation.
  - *Nothing new on disk.* `settings.json` gains only
    `deviceSync.controlPlane`, written after a sign-in at a non-default
    control plane succeeded. No request or response body is written or
    logged.
- **E-ink displays send opt-in slides off this Mac.** The panel has no
  local API, so every
  slide is posted to `dot.mindreset.tech` with the user's key and
  rendered onto the device by the vendor's service. This happens only after
  the user adds a key and switches the feature on,
  and every README says so in its own language; any change that widens what a
  slide carries widens that disclosure too. The boundaries are therefore narrow and none of them
  is optional. The only code that reaches a panel is
  `EInkSyncService`, and it reaches it only through
  `DotDeviceClient` — no new call site talks to `dot.mindreset.tech`,
  and nothing outside the service decides when a write happens. The API
  key lives in the credential vault behind `EInkCredentialStore` and is
  read through it every time; it is never copied into `AppSettings`,
  never written to `~/.vibebar/`, and never logged, not even truncated.
  The only new file on disk is `~/.vibebar/eink_state.json` through
  `VibeBarLocalStore.einkStateURL` — pushed digests, the last status,
  and the read-back render URL, nothing the panel drew. The read-back
  thumbnail is fetched only over HTTPS from `os-cdn.mindreset.tech`,
  bounded, and without the bearer token: the URL comes out of a
  response body, and a body does not get to pick who receives the key.

  **Text on the device is English and written out in full.** The panel
  is not a localized surface — it has one owner, no language setting of
  its own, and no way to ask what a glyph meant — so device-drawn
  strings stay in English and out of the i18n catalog even while the
  Settings chrome around them is fully localized. They are also never
  abbreviated: `QuotaBucket.shortLabel` ("5h", "WK") is menu-bar
  vocabulary, and a word the reader has to decode from across a desk
  costs more than the pixels it saves. Write "5 Hours" and "Weekly".

  **A name is never cut, and a figure never at all.** The panel's own
  complaint from round 2 was a column of clipped names, so the quota layouts
  fit their labels rather than truncating them: the label column grows until
  the bar would fall under `EInkPresets.barMinimumWidth`, then the slot takes
  a second line (`EInkSlotLabel.slotLines`), and a slot that still does not
  fit costs the panel its trailing slot instead of its words
  (`EInkPreset.rowCount(for:labels:)` reports what a given set of names
  actually draws). Centred cells — the rings and the rail — break a name at
  its tiers and then at its spaces, and may overhang their cell by at most
  `EInkPresets.cellSpill`. The one truncation the panel is allowed is a name
  that outruns a whole row of its own; it ends in "…" and the Studio's
  diagnostics report it. Every measurement carries
  `EInkSlotLabel.measurementSlack`, because `EInkTextMetrics` is an estimate
  of the device's font and a box sized to the estimate exactly is how "67%"
  came back from the panel as "7%".

  **A slot may wear its provider's mark instead of its name.**
  `EInkSlideOptions.labelStyle` (and the per-slot `labelStyles`) swaps the
  SubProvider tier for the same 1-bit brand mark the menu bar draws, which is
  worth 60–100 px of a 284 px row. Core cannot read the app's SVGs, so the
  App implements `EInkLogoProviding` (`EInkBrandLogos`, which rasterizes
  `ProviderBrandIcon`'s art at 4× and thresholds it through `EInkBitmap`) and
  the assembler files the results in the snapshot; a tool with no art, or a
  snapshot assembled without a provider, falls back to a two-letter monogram
  (`EInkMonogramRasterizer`) and, failing that, to the name in words. A mark
  is never a substitute for the figures beside it.

  **Fonts.** The preview bundles two faces, both under
  `Sources/VibeBarCore/Resources/Fonts/` and both recorded in
  `THIRD_PARTY_NOTICES.md`. Fusion Pixel 12px is pinned to upstream
  release `2025.08.24` — not to the newest tag — because that is the
  release whose glyphs match what the device firmware draws for its
  unsuffixed `text-pixel-12` class; later releases redraw `1` and `y`,
  so moving the pin means re-verifying against a real panel first (see
  `EInkFonts.pixelFontRelease`). The proportional faces are subsets of
  ChillDuanSans, renamed **Vibe Bar Paper Sans** because the OFL
  reserves the name "Duan" and a subset is a Modified Version. zpix,
  behind the device's `text-pixel-12-zpix` class, is deliberately
  absent: its license does not allow redistribution, so presets use the
  unsuffixed class. Do not add it, and do not un-pin either face to
  "get the latest".

  **The Canvas API's hard limits are enforced before anything is sent**,
  by `DotCanvasEncoder.Limits`: 80 elements, nesting depth 16, any
  single string 4 000 characters, `windowData` 128 KB (and `data`
  64 KB), plus a refusal of any literal `{{`, which the device would
  read as its own template syntax. They were verified on a Dot. Quote/0,
  and a payload over any of them is rejected locally with the violation
  named rather than sent and left to the panel to interpret. A preset
  that needs more elements gets simplified; the numbers are not raised
  to fit it, because they are the device's, not ours. The
  panel is always the 296 × 152 frame: portrait orientations are
  authored 152 × 296 and placed by the root's rotation wrapper, which
  centres the taller subtree and spins it about its centre. Preview and
  device share that one code path (`DotCanvasEncoder.rootElement`), so
  a layout that looks right at 90° in Settings is right on glass.

  **A combined group page is laid out screen by screen.** Its canvas is
  every screen put together (592 × 152 for two side by side), but it is
  shown on separate panels with a bezel between them, so no box may cross
  a seam. `EInkScreenGroup.canvasProfile` carries each screen's rectangle
  (`EInkDeviceProfile.panes`, runtime only) and `EInkGroupLayouts` lays a
  list template out once per screen, clamped to that screen's own margin,
  with the selection continued from one screen to the next; the group
  templates (Headline and list, Wide ledger, Card grid) decide what each
  screen draws, and only a one-picture template (heatmap, trend, harness
  tables) still spans the canvas, with its text moved off the seams.
  Capacity and pagination count screens, not area, and the Settings
  preview is `EInkPreviewPlanner.planGroup` — the engine's own
  `EInkScreenGroupRenderer.boxes`. `EInkGroupLayoutTests` audits every
  template on both arrangements; `VIBEBAR_EINK_PNG_DIR` makes it draw them.
- **The opt-in model layer sends feature requests off this Mac.** It sends
  text a feature chose to a model endpoint the user configured, so its
  boundaries are as narrow as E-ink's and none of them is optional.
  - *One code path.* `ModelGateway` (`Sources/VibeBarCore/Intelligence/`)
    is the only thing that sends a request to a model endpoint, and it
    reaches the network only through `URLSessionModelTransport`. The wire
    clients (`HTTPGenerativeModelClient`, the `DecisionModelAdapter`s) are
    built by the gateway and never by a caller; no other call site talks to
    a model API, and nothing outside the gateway decides when a request is
    sent. Callers get a `ModelResult` and must cope with `.unavailable`.
  - *Off by default, four switches deep.* Nothing is sent until the user
    turns `ModelEndpointSettings.enabled` on, configures an endpoint, routes
    a use (`decision` / `generation`) to it, and permits the caller's
    `ModelDataClass` (`metadataOnly`, `memoryNote`, `sessionExcerpt`, each
    off by default). Every call names its `ModelCallPurpose` (purpose and
    data class) and is refused, unsent, when the class is not permitted.
    Privacy mode (`CostDataSettings.privacyModeEnabled`) and demo mode stop
    every request, connection tests included (demo mode simulates a test's
    success). A day's request and token budgets and a concurrency limit are
    enforced per HTTP request: a request that waited for a slot runs the
    whole check again (demo, privacy, master switch, data class, route
    still on the same endpoint, budget) before it is sent, and each
    response's tokens are charged the moment it returns, so the generative
    fallback's per-question requests stop as soon as the budget is spent
    (answers already received are kept; `DecisionResponse.skippedReason`
    says why the rest are missing).
  - *What is sent, and where.* Only the `system` / `user` text of a
    `GenerationRequest`, or a `DecisionRequest`'s `state` and questions, plus
    the model id and the protocol's fixed fields — to the base URL the user
    typed, which `ModelEndpointURLPolicy` accepts only as `https`, or plain
    `http` to `localhost` / `127.0.0.1` / `[::1]`, with no credentials, query
    or fragment in it. No redirect is followed (same host or not), no cookie
    is stored or sent, nothing is cached, the response is cut off past
    `ModelResponseLimit.maxBytes` while it streams, and the `User-Agent` is
    the bare `VibeBar` — no user name, path or host name in any header.
    **Test Connection** sends one fixed sentence and no user data; it is the
    only request that may be sent while the master switch is off. It has
    its own fixed timeout (`ModelGateway.connectionTestTimeout`, 30 s), and
    Settings cancels it on Cancel, on leaving the page, or when the endpoint
    it tests is removed or re-pointed; a cancelled call leaves the slot
    queue at once. Lowering the concurrency limit takes effect at the next
    hand-over: freed slots are not passed on until in-flight requests are
    under the new limit.
  - *Keys.* Every API key lives in the credential vault behind
    `ModelEndpointCredentialStore` (service
    `com.astroqore.VibeBar.model-endpoints`) and is read from it for each
    HTTP request only after that request holds its slot and has passed the
    checks, so a key deleted or replaced while a call waited is never sent;
    the metered transport adds the auth header at that moment. `settings.json` holds only `apiKeyPresent`; a key is never
    copied into `AppSettings`, written under `~/.vibebar/`, logged (not even
    truncated), put in a URL, or carried by an error or MCP output.
  - *Nothing about the content is kept.* Request and response bodies are
    never written to disk or to a log. The gateway writes one `SafeLog.net`
    line per call — purpose (sanitized), data class, provider kind, outcome
    category, elapsed milliseconds, token count — and the one new file,
    `~/.vibebar/model_usage.json` (`ModelUsageStateStore`, through
    `VibeBarLocalStore`), holds today's request and token counts, budget
    refusals and the last error's category, and is not rewritten when
    nothing changed. It goes through `LastGoodStateFile` (`.bak` of the
    last good generation): a file that is there but unreadable, with no
    usable backup, is unknown — budgeted calls are refused for the rest of
    that day with `.usageStateUnreadable`, nothing is written over it, and
    on the next day it is quarantined as `.bad-<time>` before it is
    replaced. `ModelCallError` carries categories, never a server
    body.
  - *Vendors are documented, not guessed.* Each adapter cites the vendor
    page its request and response shapes come from (TypeSafe System One,
    OpenAI Decisions, Gemini Decisions; OpenAI Chat Completions, Anthropic
    Messages, Gemini `generateContent`), and tests hold fixtures copied from
    those pages. A vendor whose contract cannot be confirmed gets the
    `DecisionModelAdapter` extension point and nothing more. The generative
    fallback approximates the three decision primitives and always reports
    `calibrated == false`.
  - *Applications (session intelligence).* Code owns every flow; the model
    gives only small, narrow judgements the rules could not settle, and
    every application works — sending nothing — while the model layer is
    off or its data class is not permitted. Each has one `InsightPurpose`
    (the `ModelCallPurpose.purpose` the gateway counts and logs), a data
    class fixed in code, and its own switch in `ModelInsightSettings`
    (`modelEndpoints.insights`, all off by default, shown under Settings →
    Models):

    | Purpose | Feature | Data class | Model question | Without the model |
    | --- | --- | --- | --- | --- |
    | `insights.sessionStatus` | "Waiting for me" status (Sessions page) and turn-end notifications | `sessionExcerpt` | One Choice per session — waiting for the user or finished — over the last ≤ 600 characters of the agent's last message, asked only when the structure cannot tell | Structural rules (write age, last turn status, pending calls, last failed action, a trailing question mark); an undecided turn shows as "uncertain" |
    | `insights.workCategory` | Work category per session and spend by category (Sessions page, "Work mix") | `metadataOnly` | One Choice over a fixed set of seven categories, from title, project folder name, branch and action counts, batched | Title / branch keywords and action shape, marked "estimated" |
    | `insights.skillOverlap` | Skill diagnostics (Skills page, read-only) | `metadataOnly` | One Noul per skill pair whose descriptions share words — "could an agent confuse these" | Usage counts from `session_activity.sqlite3`, description length, trigger wording, word overlap |
    | `insights.projectAttribution` | Project suggestions for sessions outside projects | `metadataOnly` | One Choice among ≤ 8 candidate project folders plus "none", from title and paths used (home written `~`) | Paths inside a known project, project name in the title or first prompt |
    | `memory.judge` | `MemoryJudge` for the memory engine (`ModelGatewayMemoryJudge`) | `memoryNote` | classify, relate, rerank, domain check | `MemoryRuleJudge` |
    | `memory.embed` | `MemoryEmbedder` | `memoryNote` | — no configured protocol offers embeddings, so `ModelGatewayMemoryEmbedder` reports unsupported and is not installed; it never fabricates a vector | lexical and graph stages |

    Every application asks through `InsightModelClient`, which checks, before
    the gateway sees anything: the application's switch, a per-purpose daily
    cap (`dailyRequestLimitPerPurpose`, default 40, on top of the gateway's
    budgets), a ten-minute cool-down after a failure (a rate limit's
    `retryAfter` when longer) — never a retry — and the gateway's own
    `availability`, which sends nothing. Requests are batched (8–10
    sessions per request), excerpts go through `InsightText.excerpt`
    (`VisibleSecretRedactor`, `EmailMasker`, `SafeLog.sanitize`, home as
    `~`, cut to a fixed length) — and `InsightModelClient` rewrites every
    string of every request once more with `InsightText.redactingHomePaths`
    (the real home in every spelling — as given, symlink-resolved, under
    `/System/Volumes/Data` or `/private` — becomes `~` at path boundaries
    only; any other `Users/<name>` or `home/<name>` path component, under
    whatever prefix, becomes `<user>`), so no caller can
    send a home path by forgetting a parameter — and nothing a request carried or a model
    answered is written down: `~/.vibebar/session_insights.json`
    (`SessionInsightStore`, through `VibeBarLocalStore`) holds per-purpose
    counts, category verdicts keyed by provider and session id with the log
    fingerprint they were made for (a session is judged again only when its
    log changes), the user's accepted or ignored project suggestions, and
    which turn of which session was already announced. It goes through
    `LastGoodStateFile` (`.bak`, `.bad-<UTC>`; a file that is there but
    unreadable is unknown and never written over) and is flushed
    synchronously on quit. An accepted
    suggestion only changes how Vibe Bar groups the session
    (`SessionProjectlessSignals.assignedProjects`); no agent file is ever
    touched. Every threshold is in `InsightConfidence`: a model answer
    below `modelAnswer` keeps the rule's result, and anything under
    `display` is shown as "uncertain", never as a conclusion. Judgements run
    in Core actors (`SessionAttentionEvaluator`, `SessionWorkCategoryEvaluator`,
    `ProjectAttributionRunner`, `SkillDiagnosticsRunner`) driven by
    `SessionInsightsController`; a view only reads published results. Turn-end
    notifications (own switch, off by default) reuse quota alerts'
    notification permission, fire once per turn on a move from running to
    waiting, and are suppressed only while the app is active, the Workbench
    window is on screen, its Sessions page is shown and shows that session
    (`SessionViewing`). With notifications on, the shared session index joins
    the coordinator's existing budgeted background passes as the
    `notifications` consumer (a bounded recent pass every two minutes,
    discovery every ten), so new sessions are found without a page open; the
    tracked set (≤ 40 recent Claude Code / Codex sessions) is stat-ed every
    15 s and parsed only when a log goes idle with new content. The Sessions
    page's counts and *Waiting for me* group cover the page's rows only
    (`SessionStatusPassPlan`, `SessionAttentionBoard`; an empty result
    publishes an empty board), while a shown Sessions page's recent rows
    also feed the notification gate. Work categories re-run, debounced, when
    the list's structure stats fill in, judging only new or changed sessions
    (`WorkCategoryCoverage`) — plus, once the model is available again
    (any model-layer change, or a cool-down ending), the ones it so far only
    estimated by rule. Each pass kind holds an `InsightPassTicket`: an empty
    result clears its card and outdates earlier passes, a user's answer to
    a project suggestion is written synchronously and outdates the
    suggestion pass, and turning notifications off outdates the status pass
    so nothing is announced or recorded afterwards
    (`SessionTurnAnnouncements`). The status filter applies to every row by
    its own status, showing a match's ancestors dimmed as context
    (`SessionStatusFilterProjection`). Skill usage counts only the
    window's days (`SkillUsageFacts.from(_:windowDays:since:)`), pages
    through the window up to a ceiling, and a scan cut short says how far
    back it actually reached. `memory.judge` serves agents' MCP memory
    calls (`memory.search`, `memory.context`, `memory.save`) too, under the
    same daily cap, cool-down and gateway budgets; past them the rule judge
    answers without an error.
  - *No MCP surface.* No MCP tool reaches the gateway. Widening what is sent
    (a new data class, a new caller, a new kind of content) widens the
    READMEs' privacy section in the same change.
- **The exit region guard asks a provider's own host which country it sees.**
  AQ routes each provider through a proxy rule for one country; a broken
  rule must stop a background refresh, not send the account out from
  somewhere else. This is a request of its own kind off this Mac.
  - *One code path.* `ExitRegionGuard` (`Sources/VibeBarCore/Services/`) and
    nothing else sends it: `GET https://<host>/cdn-cgi/trace`, on the host the
    adapter is about to contact, because proxy rules are per domain. It
    carries no cookie, key, account or query, follows no redirect, uses no
    cache, opens its own connection, and leaves the proxy settings alone, as
    the adapters do.
  - *What is kept.* The two-letter country and the time, in memory. The
    answer also names the exit IP; the parser reads the `loc=` line only, and
    the address is never stored, logged, synced, shown or given to MCP. The
    country is shown on the card and in Settings; `logSafeMessage` and
    `agentFacingMessage` leave it out.
  - *Off until a list is written.* `AppSettings.exitRegionGuard` is
    `{ "rules": { "<company id>": ["JP"] } }`, edited in `ExitRegionGuardRow`
    on each core company's page and on TypeSafe's. There is no master
    switch. A `ToolType` raw value as the key overrides the company; that is
    how TypeSafe's row is stored, and it works hand-written for any other misc
    provider, which has no row.
  - *Fail closed where a check exists.* Every traceable host of the tool must
    answer with an allowed country. Another country, `XX`, `T1`, no `loc`, a
    redirect, a non-200 or five seconds without an answer gives
    `QuotaError.exitRegionBlocked`, and the provider is sent nothing, sign-in
    refresh included. It is not a credential state, so the card says so at
    once over the last reading. A host without a trace (Google, Cursor,
    GitHub and others) **cannot be verified and refreshes as usual**, and
    Settings says so.
  - *The table is the contract.* `ExitRegionHosts` lists every host each
    `ToolType` and billing console contacts. `ExitRegionHostTableTests` reads
    the adapters' sources and fails on an unlisted host. An endpoint moved by
    an environment override (`OPENROUTER_API_URL`, `Z_AI_API_HOST`, …) is not
    followed.
  - *Every background path asks.* `QuotaService.refresh` covers the scheduler
    and every direct caller. Paths beside it ask for themselves: console
    credit reads, the Claude routines web view, the Claude organization
    lookup, `HiddenCookieRefresher`, Gemini cookie validation, the Cursor
    cost ledger, the account-events probe and each history import page. A new one must too. Sign-in
    windows the person opens, `ChatGPTChatProbe`, status pages and the model
    layer do not ask.
  - *Passes are reused for 60 s* per host, and dropped on wake, on a network
    path change and on a settings edit; failures are never reused. A proxy
    app switching nodes changes no network path, so that window remains.
  - *Limits.* A trace speaks for the IPv4 or IPv6 route its own connection
    took. A provider connection already open keeps its route. Web views and
    command-line tools connect from other processes.
- **Performance.** Avoid `TimelineView(.periodic(...))` in deep view
  trees that may be eagerly instantiated; prefer scoping to the visible
  surface. The mini window's screen position is persisted to its own
  JSON file (`mini_window_geometry.json`, one entry per window) — don't
  fold it back into `AppSettings`, because every settings write fans out
  to every Combine subscriber. The same reasoning gives the discovered
  quota buckets their own file: `quota_field_registry.json`, written by
  `QuotaService` when an adapter returns a bucket the static
  `MenuBarFieldCatalog` doesn't list.
- **The Sessions page reads its numbers from one place and draws them
  lazily.** Four columns — harness column, list, conversation, contents —
  over `SessionsPageController`: `SessionManagerModel` still pages the
  index, searches, deletes and resumes; `SessionNavigationModel`,
  `SessionListModel` (App) and `SessionConversationModel` (Core) are
  `@Observable` models for what each column draws. Harness counts are
  `SessionVisibleRows` (what `sessions.list` returns); "includes N
  threads" is counted within those listed rows from the structure sidecar
  (`SessionStructureService.threadCounts(visiblePaths:)`). A row's tokens
  and cost, the masthead and the contents column all come from the same
  `SessionStats` of the same sidecar row (`SessionStructureService.listings`,
  `outline(for:)`), the masthead's prompt / tool-call counts equal the
  contents column's sums (`SessionConversationTOCEntry.totals`), and an
  Auto Review count is `SessionReviewIndex.reviewSet` everywhere, MCP's
  `sessions.transcript` included. `SessionCountsConsistencyTests` holds all
  of that to one synthetic home; add a surface, add it there. Rules the
  profiling of a 1 000-message conversation paid for:
  - Wrap a scroll view that sits in a stack, an inset or a flexible frame
    in `LazyScrollContainer`. Those containers size a child by asking what
    it would like to be, a scroll view answers by measuring its whole
    content, and for a lazy list that is every row — one layout pass
    measured every turn in the window, a 1.4 s stall while scrolling.
  - Read an observed value once in the parent and capture it; a read inside
    a `ForEach` row closure makes every built row an observer, so one
    selection change woke every list row.
  - Write an observed property only when it changed (`update(_:_:)` in
    `SessionConversationModel`): observation has no equality check and a
    no-op write still wakes every reader.
  - No per-row visibility reports (`onScrollTargetVisibilityChange` fired
    hundreds of times while a conversation opened). Paging hangs off one
    `onScrollGeometryChange` boolean per edge; the turn being read off
    header-row `onGeometryChange` booleans, coalesced.
  - Open at the end by the initial offset of a scroll view built on the
    final rows (`contentToken`), not by a scroll-to-end, which on a lazy
    list lays out every row in between.
  - Spread work over frames, never one big one: an open publishes the
    masthead and contents, then the newest turn, then the rest of
    `initialTurns` a turn a frame (`loadWhole`, `nextFrame`); a page of a
    file held in memory joins a turn a frame (`grow`); an opening process
    lists `firstFrameSteps` steps, the rest a frame later. A scroll view
    resting on its end stays there while content grows above it, so none
    of this needs a scroll request.
  - Prompts and answers are one TextKit 1 text view each
    (`SessionRichTextView`): the attributed string — headings, prose, code
    and tables as rounded cards (`NSTextBlock`, `NSTextTable`) — is built by
    `SessionRichTextBuilder` (App), which the page hands the model as a
    `SessionConversationRendering`; the model runs it off the main actor
    with the presentation and caches the result per text and size, carried
    through Core as an opaque `SessionRenderedText` so Core stays free of
    AppKit. The view measures once per width. A SwiftUI text per run of
    prose and a grid cell per table cell were hundreds of views per open.
    It also makes the text selectable.
  - The contents column is an AppKit table (`SessionOutlineTable`) whose
    row heights come from widths measured off the main actor
    (`measuredEntries`, with the rendering's measure), and it stays mounted
    while a session loads; so
    does the turn list under the raw transcript. Building either per open
    was most of what opening cost.
  - Keep responders few: no hover state on rows that repeat (steps,
    contents entries), one tooltip per list row instead of one per chip,
    none on per-turn headers or badges. With an accessibility client
    attached, SwiftUI walks every responder on each update
    (`AccessibilityNode.updateFocus`), and the window walks them again for
    drag regions.
  - Where a session sits project-wise is decided in one pure function,
    `SessionProjectScope.placement` (Core), and carried on the row
    (`SessionManagerModel.Row.project`) — the list grouping, the row chip,
    the masthead chip and the label search all read it, nothing derives it in
    a `body`. The harness's own facts come first: Codex Desktop's
    `projectless-thread-ids` and the roots it recorded per thread
    (`~/.codex/.codex-global-state.sqlite`, `settings` scope `global`; the
    legacy `.codex-global-state.json` only when the database is absent), its
    "Folder for chats outside projects" setting (`[desktop]
    projectlessWorkspaceRoot` in `~/.codex/config.toml`, absent at the
    default `~/Documents/Codex`), and an AntiGravity IDE conversation with no
    workspace. Then the app-owned scratch folders, anchored at the real home:
    Codex's `<root>/<YYYY-MM-DD>/<slug>`, Claude Desktop's
    `Library/Application Support/Claude/scratch-workspaces/<a>/<b>/<scratch>`
    (the app's own test), `~/.gemini/antigravity{-cli,,-ide}/scratch`. A
    look-alike path elsewhere stays a project. The settings are read off the
    main actor into `SessionProjectlessSignalsCache`, re-read only when a
    watched file's size or date moved, and a change rebuilds the rows.
    *Outside projects* and *No folder recorded* are different buckets.
  - A full-text hit is located, not re-searched: the turn view looks for the
    term in the prompts and answers it already holds
    (`SessionConversationModel.focusSearch`), reveals that turn once, and
    passes the term to that turn's rows only; `SessionTextView` tints it with
    layout-manager temporary attributes, so the cached attributed string is
    never rebuilt. The raw view marks the hit message, seeds its find bar
    with the term (whose counter and previous / next then walk the session)
    without a second scroll, and caches each highlighted body per (session,
    message, term, fold) in `TranscriptHighlightCache`. Both match by
    `SessionSearchHighlight` — the index's rule, bounded to 200 ranges in the
    first 256 K UTF-16 units — and clearing the search clears the marks.
  - Markdown export renders in Core (`SessionMarkdownExport`, pure) off the
    main actor with a Cancel button: the turn view's own turns when it holds
    them in full detail, otherwise the raw transcript as loaded (or read under
    the same 32 MiB head bound, with a note saying the export is partial).
    It contains only what the page shows — cleaned prompts, one-line step
    summaries, answers, thinking summaries only on request — and writes the
    home directory as `~`.
  Measured on a release build with a run-loop probe: opening a 66-turn,
  25 MB synthetic rollout shaped like the 23 MB / 1 247-record one the
  page was first profiled on (its last turns answer with tables) runs no
  single main-thread callout much past 16 ms of CPU, against ~115–130 ms
  before; paging, expansion, scrolling and hover stay in that range. The
  raw transcript (the legacy `TranscriptView`) is the slowest open left.
- **JSONL parsing must be O(n).** Go through
  `CostUsageScanner.forEachJSONLLine`, which forwards to the package's
  `JSONLLineScanner.forEachLine`: a moving cursor, not `removeSubrange`.

### 7.0 Browser cookie imports

Three rules keep the browser-cookie importers (the four core providers'
`*BrowserCookieImporter`s and `MiscCookieResolver`) honest:

- **A browser is a source only when it is installed.**
  `BrowserDetection.isCookieSourceAvailable` and `hasUsableProfileData`
  require the app bundle (`/Applications` or `~/Applications`) as well
  as data on disk; Safari is exempt. An uninstalled browser leaves its
  profile and cookie store behind but takes its Safe Storage key with
  it, and a read of that leftover fails as if Keychain had refused —
  which used to park the browser in a six-hour cooldown that every
  other provider's empty import then got blamed on.
- **The silent gate asks each browser about its own key.**
  `BrowserCookieAccessGate.shouldAttempt` preflights the browser's own
  `safeStorageLabels` (the whole catalogue only for a channel that lists
  none, as SweetCookieKit does): readable → read; would prompt → cooldown;
  absent → skip with no cooldown, because a missing key is not a refusal.
  `activeCooldowns` leaves uninstalled browsers out.
- **The user's browser choice is one setting, read everywhere.**
  `AppSettings.cookieImportBrowsers` (SweetCookieKit `Browser` raw values
  in preference order; nil = every installed browser) is mirrored into
  `BrowserCookieImportPreference` by `AppEnvironment`. The core importers
  take `BrowserCookieImportPreference.order` as their default order and
  the misc resolver narrows each provider's order with `restrict(_:)`; a
  provider's own `preferredBrowser` still wins for that provider.
  `BrowserSelectionView` is the picker, shown in Settings › Misc
  Providers and in the setup assistant's browser-cookies step; it lists
  `BrowserCookieImportPreference.available()` — installed browsers, even
  when their cookie data is not yet accessible. The picker reports an
  unavailable cookie store separately and can re-check it; importers still
  require the stricter cookie-source gate. Ticking every browser back on
  clears the choice.

### 7.0.1 A parser fix and an index that already read the file

`SessionIndexService` skips a file whose size and mtime have not moved,
which is what makes a refresh cheap — and what makes a *parser* upgrade
invisible: nothing about the file changed, so the better reading is never
asked for. `SessionIndexReparse` drops the affected rows from
`session_files` once per version at launch, so the next pass re-reads those
files; it never touches `sessions` or `session_messages`, so nothing
disappears from the Workbench meanwhile. Each version is one entry in
`SessionIndexReparse.steps`, and a step drops cursors one of two ways: a
whole provider (`providers`, what v1 does for AntiGravity's new titles), or a
`TargetedDrop` that picks rows out by what they say, for a fix that touches a
few files of a large tree. v2 is the targeted kind: it drops only the Codex
Auto Review rows whose variant names the row itself — the pre-0.142 shape
`CodexReviewLinkRepair` re-points on the indexing adapter — so a few hundred
rollouts are re-read rather than the whole Codex archive. When a kit upgrade
or a host-side correction changes what already-indexed rows should say, bump
`currentVersion` and append a step; never edit a shipped one, because its
version is already stamped on every Mac that ran it. A launch runs every step
newer than its stamp, in order, behind `SessionIndexMaintenanceGate`, and
stamps each step only after every one of its deletes reports `SQLITE_DONE`,
so a pass that is already walking those files cannot skip one on a cursor
being deleted, and a refusal is retried on the next launch rather than
recorded as done. A dropped cursor only marks a file for re-reading, so when
any step dropped one, the launch requests a full pass through the shared
coordinator (the budgeted background slices skip oversized whole-file
sources). Every pass waits for the cursor preparation, so an overlapping
manual refresh can satisfy that re-read. An agents-only Mac also gets the
repair.

### 7.1 Provider and harness naming

Vibe Bar names a provider along **two orthogonal axes**. A surface picks
one axis and stays on it; never mix levels of the two in one list.

**The catalogue.** Companies, products, SubProviders, harnesses, price
families, shared-pool definitions and brand marks are one set of tables:
`ProviderCatalog` in `Sources/VibeBarSyncKit/ProviderCatalog/`, with a
typed identifier per kind (`CompanyID`, `ProductID`, `SubProviderID`,
`HarnessID`, `PriceFamilyID`, `BrandMarkID`, `PoolID`) whose stability
rules are in `CatalogIdentifiers.swift`. The quota axis resolves through
one entry point, `ProviderCatalog.quotaIdentity(tool:bucketID:)` —
company, product if any, SubProvider, names, mark and grouping in one
answer, so Grok Bot's bucket rule lives in one place; `ToolType.hierarchy`,
`quotaSubProviderName`, `chatGPTQuotaTitle`, `BrandMark.company` /
`.subProvider` forward to it. A harness records the company it is filed
under for display (`companyID` — not who made it) and its **ledger
classification** (the ledger tool its rows are stored under, explicitly,
plus that tool's SubProvider and whether it is the tool's default
harness — storage, not billing; one event is never counted against two
SubProviders). A price family's no-quota prefixes and aliases say only
which table a no-quota harness's model label is tried against — not that
it has a price there, nor who built the model. The kit names marks by
`BrandMarkID` and each client draws them (every entity, and
`ProviderCatalog.providerMark(_:)` for an id, gives Apple clients the full
`ProviderMark`); draw scale, SF Symbol fallbacks and accents are
Apple-only and stay out of the contract. The kit does not depend on agent-session-kit:
Core owns the `Harness` ↔ `HarnessID` bridge (`Harness+Catalog.swift`),
and `ProviderCatalogTests` holds the lists and display names equal, as it
does the remaining switches (`Harness.quotaTool`, `companyName`,
`defaultHarness(for:)`, `coreProviderRepresentative` / `Members`).
`docs/provider-catalog.md` (with the open questions the code does not
answer) and `docs/contracts/provider-catalog-v1.json` are generated from
it — regenerate with
`VIBEBAR_WRITE_PROVIDER_CATALOG=1 swift test --filter ProviderCatalogContractTests`,
then `Scripts/generate_quota_naming_contract.py` — after any catalogue
change and after any change to a file under `Resources/ProviderIcons`,
whose digests the contract carries. A mark's id is the id of the entity
it stands for (company, product, SubProvider, harness-only, pool), never
a file or adapter name (`CatalogIdentifiers.swift`). The tables below are a
reading aid; where they and the catalogue differ, the catalogue wins.

**Quota axis** — what an account is billed against. L1 company → L2
SubProvider → L3 quota / model group. Source of truth: the SubProviders
in `ProviderCatalog`, surfaced through `ProviderHierarchy.swift`,
`ToolType.hierarchy` and `ToolType.quotaSubProviderName`.

| L1 company | L2 SubProvider        | L3 quota / model groups                  |
| ---------- | --------------------- | ---------------------------------------- |
| OpenAI     | ChatGPT Agentic       | All Models, Codex Spark …                 |
| Anthropic  | Claude                | All Models, Sonnet, Opus, Fable …         |
| Google AI  | Gemini Web            | 5 Hours, Weekly                           |
| Google AI  | AntiGravity           | Gemini Models, Claude & GPT Models        |
| SpaceXSI   | Grok                  | Weekly Credits — on The X Subscription the one pool, drawn once under the plan's name with per-product shares |
| SpaceXSI   | Grok Build            | Weekly (The X Subscription pool); Grok Build Models, Other Models (legacy plans). Named Cursor until 2026-12 |
| SpaceXSI   | Grok Bot              | Weekly (cloud-only SubProvider)           |
| Meta AI    | Muse Code             | 5 Hours, Weekly                           |
| Meta AI    | Muse                  | Weekly                                    |
| Cognition  | Devin                 | Daily, Weekly                             |
| Mistral AI | Mistral Vibe          | Monthly                                   |

**Cursor is Grok Build.** Only the names shown changed: the SubProvider's
`name` / `toolName`, field titles, plan prefixes. Everything stored, synced
or shared with Vibe Bar Desktop keeps the old word: `ToolType.cursor`,
`SubProviderID.cursor`, `misc-cursor`, bucket and group keys
(`cursor.models`), the `cursor` harness (the Cursor app's own sessions, still
called Cursor), event identities, `ProviderIcon-cursor`. Three places translate
between the two: `QuotaGroupLabelLocalizer.renamed` (a stored `groupTitle`),
`QuotaShareVocabulary.displayLabels` (a stored product share, which folds into
Grok Build's row), and `ToolType.storedSubProviderName(_:)` (Overview card ids
and custom SubProvider labels, whose keys carry a name). "Cursor" stays where
it means the app, its domain or its files.

**The X Subscription.** SpaceXSI bills Grok (Chat, Imagine, Voice, Bot, Build)
and Cursor from one weekly pool. When the **Grok account** is on it, the
SpaceXSI family shows exactly one SubProvider, "X Subscription": Grok's
Weekly bucket with its per-product `shares`, and no Cursor or Grok Bot row
anywhere (popover, Overview, provider page, usage table, menu bar, mini
windows, e-ink, quota alerts). The rule lives in
`XSubscriptionPolicy.isUnified(grok:)` and reads only Grok's last
successful snapshot: `AccountQuota.xSubscription`, which
`GrokQuotaAdapter.xSubscriptionFlag` sets from the credits JSON's
`isUnifiedBillingUser`, the subscription list's `BILLING_SYSTEM_COMMERCE`,
or (only when the JSON did not answer) the RPC's field 11 — any positive
wins, no signal at all is `nil` and `QuotaService` keeps the previous
answer; a cache from before the field falls back to "the Weekly carries
shares". While unified, Cursor's account (`misc-cursor`) is not polled by
the scheduler's automatic paths (timer, popover open, unnamed stale and
window-boundary sweeps — `QuotaRefreshScheduler.automaticAccountFilter`);
a refresh that names it still runs (its Settings section, MCP
`quota.refresh` with `tools: ["cursor"]`, stale-only or forced),
`AppEnvironment.quota(for: .cursor)` answers `nil`, and MCP `quota.get`
leaves it out unless `tools` names `cursor`; the Grok account answers
`subProvider: "X Subscription"`. Its cached data and Keychain items stay.
A Grok account that is not unified keeps the legacy behaviour, including
the pairing with a unified Cursor seat by reset (`SharedPoolSummary.make(grok:cursor:)`).
Cursor can wrap its stored token as `cursor-safe-storage:v1:<base64>`.
Quota refresh reports `QuotaError.cursorSessionEncrypted` when that is
the only session. MCP `status.get` with `cursorAccountEvents: true`
explicitly runs the account-events probe for the last seven days. With
SpaceXSI and agent refresh tools enabled and Cost Privacy Mode off, a valid
macOS `v10` blob can use the "Cursor Safe Storage" Keychain grant. The app
reads the item. macOS can update its access control when the person chooses
Always Allow. User cancellation and authentication failure are held for the
app run or until an accepted `status.get` request with
`cursorAccountEventsRetry: true` resets them. Network
work is bounded to 90 s and 4 MiB per page. When a WAL exists without its
shared-memory index, the SQLite reader can fall back to the last checkpoint.
The probe reads `POST https://cursor.com/api/dashboard/get-filtered-usage-events`.
When the legacy response is empty or cannot be decoded, the probe can also read
`GET https://cursor.com/api/dashboard/v2/query-billing-items` for personal usage.
Both requests share the 90 s deadline and the 20-page budget. Each page is
limited to 4 MiB, and redirects are refused. Only a first-page empty JSON
object is classified as a legacy omission. An empty object during pagination
produces a typed decode error. Billing continuations are limited to 1–4096 ASCII
bytes from the Base64 and Base64URL alphabets and checked for reflected
credentials before they enter a request URL. Response shape reports known
schema keys and counts unknown keys. A complete v2 run adds fixed enum
buckets, cross-counts, timestamp format and frequency counts, and aggregate
billing-ID, token and price checks. The diagnostic keeps billing IDs in memory and only
counts repeats. It never changes history, the usage ledger or device sync.

**Explicit Cursor history import.** `status.get` with `cursorHistoryBackfill: true`
selects the personal v2 feed instead of the diagnostic, with the same auth,
privacy, exit, timeout and page gates. The reply's `cursorAccountEvents.importedEvents`
counts newly committed rows. Repeating the call extends the history by up to
30 days and refreshes the newest interval with up to one day of overlap.
An incomplete page chain commits nothing. After truncation, the next call
uses a shorter interval. Server continuations never leave memory.

The existing `usage_events.sqlite3` keeps per-account time bounds in
`ledger_meta` and hashes of account fingerprint plus billing item ID in
`cursor_cloud_ids`. Prune IDs with their days and clear both on erase.
This network source has no file scan cache or `.seen` marker.
Reserve tool `cursor` with harness `grokBuild` for these rows. Count metered
`cursor`, `grok-bot` and `grok-chat` usage with a stable ID. Do not infer
API cost from contracted pricing. A legacy Cursor day takes precedence over all
three products. Local Grok events displace only the cursor product for
the day, with a one-day margin around desktop receipts. Product and day
shares in `usage_source_rollups` allow the same adjustment after folding.
This can omit unrelated editor usage on covered days. Keep the fallback local, out of hourly requests,
legacy summaries, token days and UTC transfers sent to peers. See
[the history guide](docs/grok-usage.md).

**Sources and their switches.** A company page in Settings
(`CompanySettingsPage`) lists its data sources: subscription quota,
subscription credits, API credits, Duet, or a whole product. Each has one
switch and one connection block, and off means drawn nowhere.

- `DisplayItemCatalog` (`Sources/VibeBarCore/Display/`) names them.
  `AppSettings.displayItems` holds only what the person set, unknown ids
  included; an API-credit switch is also written to `enabledConsoleCredits`,
  which is what older builds read and what this one reads back. A company
  with one source has one switch, the company's own.
- `SettingsStore.displayVisibility` is the answer, resolved once per change.
  **Draw from `AppEnvironment.quota(for:)` or `displayedQuota(accountID:)`**,
  which have gone through `DisplayVisibility.project(_:)`; a surface that
  lists fields, lanes or tools itself asks `showsBucket`, `showsQuota` or
  `showsUsage`. `quotaService.cachedQuota(for:)` is the whole reading, for
  recording, forecasting, publishing and MCP.
- Off is display only. The account is still polled, cached, recorded and
  answered over MCP; it raises no alert. API credits are the exception:
  their reader stops, because nothing else rides on that request.
- Usage reports read from the ledger (the Workbench Usage page and the E-ink
  usage slides) count every harness on this Mac, whatever is hidden. The
  popover's cost cards and totals follow `showsUsage`.
- A saved menu bar strip, mini window, canvas or E-ink slide is filtered
  when drawn (`DisplayVisibility+Layouts.swift`), never edited, and an
  editor that reorders what it shows keeps the rest in place
  (`reordering(_:to:)`).
- Hiding a company reached only the pages before `displayItems` existed. The
  one-time migration records companies a saved layout still drew
  (`company-<tool>/saved-layouts`) so an update removes nothing; using the
  company's switch clears the record. Pages, reset records and alerts leave
  such a company out: they ask `showsCompany(of:)`.
- A new source needs a catalogue entry, a name, a `SourceControls` case, and
  its own way through `project(_:)` if it is not a bucket.

Every company and misc provider starts **hidden**: a fresh install shows
none until onboarding or Settings turns one on
(`AppSettings.defaultVisibleCoreProviders` and the misc instances are
empty/off), and a company a later build adds is appended to a saved
`coreProviderOrder` without joining `visibleCoreProviders`. Only a settings
file that predates the visibility keys decodes as "all shown".

**Usage / cost axis** — where the tokens were actually spent. The unit is
the local **harness**: the CLI or app that produced the sessions we
scanned. It is neither the company nor the quota SubProvider. Source of
truth: agent-session-kit's `Harness.swift` (`HarnessCatalog` holds the
display names). The mapping from a harness onto the quota axis —
`quotaTool`, `company`, the filter chips — is Vibe Bar's: recorded in
`ProviderCatalog.harnesses` (as a ledger classification) and exposed on
`Harness` by
`Sources/VibeBarCore/Models/Harness+Quota.swift`.

| Harness       | L1 company | Local evidence                                      |
| ------------- | ---------- | --------------------------------------------------- |
| Codex         | OpenAI     | `~/.codex/sessions` (`rollout-*.jsonl`, or `rollout-*.jsonl.zst` once Codex's `local_thread_store_compression` has compressed a week-idle thread — read through `SessionLogByteReader`, keyed on `CodexRolloutFile.canonicalPath`), every other `originator` (`Codex Desktop`, `codex-tui`, `codex_cli_rs`, `codex_exec`, `codex_vscode`). The cost scan also bills a parent thread for the auto-review (guardian) requests it logs as `raw_response_completed`, once per response id with the guardian's own rollout (`codexGuardianCopy`); the parent's session structure leaves them out — its one deliberate gap from the ledger |
| ChatGPT Work  | OpenAI     | same tree, `originator` == "codex_work_desktop"      |
| Claude Code   | Anthropic  | `~/.claude/projects`, `~/.config/claude/projects`; the cost scan also reads `<session>/subagents/model-calls/calls.jsonl.record` (requests outside any conversation). A session's totals on the Sessions page fold in its agent transcripts under `subagents/` and `subagents/workflows/wf_*/` and that record (`ClaudeSubagentUsage`) — regular files in real directories only, no link followed at any level, bounded per fold |
| Claude Cowork | Anthropic  | `…/Application Support/Claude/local-agent-mode-sessions/**/.claude/projects` |
| Gemini CLI    | Google AI  | `~/.gemini/tmp/*/chats/session-*.jsonl`, telemetry log |
| AntiGravity   | Google AI  | `~/.gemini/antigravity{,-cli,-ide}/conversations`    |
| Grok Build    | SpaceXSI   | `~/.grok/sessions/**/updates.jsonl` — usage from each `turn_completed`'s `usage.modelUsage`, cost from its `costUsdTicks` |
| Cursor        | SpaceXSI   | `~/.cursor/chats/**/store.db` and, since 2026-10, `~/.cursor/projects/<slug>/agent-transcripts/<id>/<id>.jsonl` for sessions; dashboard events for cost |
| Grok Bot      | SpaceXSI   | `~/Library/Application Support/Grok Bot/sand-client-persistence` — sessions only; quota rides in on Cursor's `grok_bot_weekly` bucket |
| Muse Code     | Meta AI    | `~/.local/share/muse/sessions/YYYY/MM/DD/<id>/session.jsonl`, plus `<id>/subagent/*` for reminder children |
| Muse          | Meta AI    | `~/Library/Caches/ConversationCache/hatch-*.json` (Muse.app) — sessions only; the UUID-named files beside them are Meta AI.app's |
| Devin         | Cognition  | `~/.local/share/devin/cli/sessions.db` — one database for every session of the `devin` CLI and the Devin app |
| Mistral Vibe  | Mistral AI | `~/.vibe/logs/session/session_<utc>_<id8>/{meta.json,messages.jsonl}`, sub-agents under `agents/`; Vibe 3.1's unified store `~/.vibe/logs/session/unified/<id>/` (sessions only — the cost scan still reads the legacy `meta.json` totals) |
| DeepSeek Harness | DeepSeek (no tracked quota) | `~/.dsh/sessions/<cwd>/<id>/session[.v<N>].jsonl[.zstd]` (`dsh` CLI and app) |
| OpenCode      | OpenCode (no tracked quota) | `~/.local/share/opencode/opencode.db`, one row per session |
| WorkBuddy     | Tencent (no tracked quota) | `~/.workbuddy{,-ai}/workbuddy.db` rows and `projects/**/<id>.jsonl` logs |
| CodeBuddy Code | Tencent (no tracked quota) | `~/.codebuddy/projects/**/<id>.jsonl` (same `WorkBuddySessionAdapter`) |

Consequences worth stating out loud:

- Quota surfaces (Overview, mini window, menu bar, Settings) speak
  company / SubProvider / group. Usage and cost surfaces (Workbench
  Harness Mix, harness filter, cost cards) speak harnesses, grouped or
  filtered by company. **The Sessions page is a usage surface**: its rows
  are labelled with the harness, its Harness menu lists individual sources,
  and its separate Company menu is the only L1 batch control.
- "Gemini Web" is a quota SubProvider with **no** local usage; the
  deprecated CLI's historical tokens are always labelled "Gemini CLI".
- The ledger stores the harness per detail row *and* per daily rollup.
  Rows written before the dimension existed are backfilled from
  `Harness.defaultHarness(for:)`, so ChatGPT Desktop usage already folded
  into rollups stays attributed to "Codex"; only detail rows get
  corrected by a re-scan.

#### Coverage matrix

What Vibe Bar can say about each harness from purely local evidence.
"Sessions" means a listed, readable, searchable row in the Workbench's
Sessions page; "Delete" is § 5's read-only rule.

| Harness       | Model                              | Usage / cost              | Sessions                    | Delete |
| ------------- | ---------------------------------- | ------------------------- | --------------------------- | ------ |
| Codex         | ✅ `turn_context.model`            | ✅ local rollouts         | ✅ `CodexSessionAdapter`     | ✅ |
| ChatGPT Work  | ✅ same, `originator`-separated    | ✅ local rollouts         | ✅ same adapter, own harness | ✅ |
| Claude Code   | ✅ `message.model`                 | ✅ local JSONL            | ✅ `ClaudeSessionAdapter`    | ✅ |
| Claude Cowork | ✅ `message.model`                 | ✅ local JSONL            | ✅ `ClaudeCoworkSessionAdapter` | ❌ Claude.app's container |
| Gemini CLI    | ⚠️ newer vintages only             | ✅ telemetry + chat JSONL | ✅ `GeminiSessionAdapter`    | ✅ |
| AntiGravity   | ✅ `gen_metadata` turn             | ✅ conversation databases | ✅ `AntigravitySessionAdapter` | ❌ live WAL handles |
| Grok Build    | ✅ `current_model_id`              | ✅ per turn and model, Grok's own cost | ✅ `GrokSessionAdapter`      | ✅ |
| Cursor        | ⚠️ when a turn recorded one        | ☁️ dashboard events only  | ✅ `CursorSessionAdapter`    | ❌ store stays open |
| Grok Bot      | ❌ never recorded locally          | ❌ cloud-only             | ✅ `GrokBotSessionAdapter`, read-only | ❌ the app's own cloud cache |
| Muse Code     | ✅ `model_completed.model`         | ✅ local logs, API rates  | ✅ `MuseSessionAdapter`, read-only | ❌ the CLI indexes and locks it |
| Muse          | ❌ never recorded locally          | ❌ no tokens in the cache | ✅ `MuseAgentSessionAdapter`, read-only | ❌ the app's own cache |
| Devin         | ✅ `metadata.generation_model`     | ✅ per response, by model | ✅ `DevinSessionAdapter`, read-only | ❌ rows in another app's live database |
| Mistral Vibe  | ⚠️ the session's last model only   | ⚠️ per session (no per-turn usage in the log), dated at its start, API rates; a unified-store session (`unified/<id>`) is its own source, replacing its legacy copy, and stays unpriced without a model id | ✅ `MistralVibeSessionAdapter` (legacy + unified), read-only | ❌ |
| DeepSeek Harness | ✅ the reply's own response     | ✅ per reply (kit `tokenUsage`), priced by model | ✅ `DeepSeekHarnessSessionAdapter`, read-only | ❌ a running `dsh` holds `session.lock` |
| OpenCode      | ✅ per message                     | ✅ per message, priced by provider + model | ✅ `OpenCodeSessionAdapter`, read-only | ❌ rows in a live database |
| WorkBuddy / CodeBuddy Code | ⚠️ logs only, mapping unverified | ⚠️ per reply from the logs, **not verified against real data**; implausible shapes skipped | ✅ `WorkBuddySessionAdapter`, read-only | ❌ |

**Harnesses without a tracked quota.** DeepSeek Harness, OpenCode, WorkBuddy
and CodeBuddy Code (agent-session-kit 0.14) have sessions and a maker but no
quota `ToolType`: they run whatever model or plan the user points them at, so
`Harness.quotaTool` is `nil` for them (`hasQuota == false`) and `company`
with it. `companyName` still names the maker (DeepSeek, OpenCode, Tencent).
Their usage lives in the ledger under `ToolType.noQuotaHarness`
(`Harness.ledgerTool`), which is **not a provider**: `isQuotaProvider` is
false, so it is off `quotaProviderCases`, the Misc page, the dedicated
cards, `costAwareProviders` (cost cards and `cost.*`), status pages, the
MCP `tools` enum and `UsageProviderStat.mergedByCompany` (`groupBy:
provider`, the company mix). Every usage surface — the Usage page, its
filters, trend splits and rankings, `usage.*` — shows the rows under their
harness names. `CostUsageScanner.scanNoQuotaHarnesses` reads them through
the kit's `SessionUsageReporting.tokenUsage`, one ledger source per session
(`noQuotaHarnessSourceKey`), with `scanCoverage`, `DiscoveryOutcome` (each
existing root must list) and `noQuotaHarnessParserVersion`. A row's model is
`<provider>/<model>` as the store recorded them
(`noQuotaHarnessModelLabel`) and is priced by
`CostUsagePricing.noQuotaHarnessPricing`: a first-party provider with a
table is looked up there only, a first party without one (DeepSeek,
MiniMax, Qwen, …) stays unpriced, a gateway prefix is peeled down to the
model id's family; nothing else is priced. WorkBuddy's token mapping is
unverified (no real session on the development machine): a reply whose raw
`providerData.usage` does not add up (`workBuddyUsageIsPlausible`) is not
counted. Cursor's agent transcripts carry no tokens and stay without usage.
Their mark
is OpenCode's own (`ProviderIcon-opencodego`) for OpenCode and an SF Symbol
placeholder for the rest (`Harness.placeholderSystemImage`), tinted by
`Theme.harnessAccent`. A child row the kit marks `subagent:<parent id>`
(`SessionSummary.parentSessionID`) nests under its parent on the Sessions
page through `SessionThreadTree.Entry(id:summary:…)`, since these providers
have no structure parser. Placeholder titles (AntiGravity's `Conversation …`,
Cursor's `Agent …`) are the kit's call — `SessionSummary.hasPlaceholderTitle`
/ `placeholderTitle(provider:sessionID:)` — and `SessionDisplayTitle` skips
them.

A harness without a structure parser still gets a masthead: the conversation
pane asks its source for `detailStats(for:)` when `supports` turns the
session down, and the app's source answers through
`SessionDetailStatsService` (AntiGravity today). It reads the conversation
database's counts and step times once per selection, off the main actor
(`AntigravitySessionFactsReader`: prompts are `step_type` 14, tool calls are
the agent response's (type 15) payload field 20 → repeated field 7, a step's
creation time is `metadata` field 1), and takes models, tokens and cost from
the ledger's rows for the conversation id (`UsageEventLedger.sessionModelUsage`,
`SessionUsageSource.usageLedger`) — the Usage page's numbers — falling back to
the database's own request totals, unpriced, before the scan has reached it.
Cached by the `.db` / `-wal` fingerprints and the ledger's content revision.

Where a ⚠️ appears the log genuinely does not carry the value — an aborted
Cursor conversation records no `modelName` at all, and old Gemini CLI
chats predate the per-turn `model` field. Leave those `nil`. Never infer a
model from the provider's "usual" one; a wrong model on a row is worse
than an empty chip, and it would also be wrong at pricing time.

Cursor's tokens stay remote on purpose. The nested field-5 accounting in
its blobs is context-window bookkeeping, not billable usage, so the
Sessions page lists Cursor conversations while the cost cards keep
sourcing Cursor from the dashboard — do not "fix" that by inventing local
counters.

Grok Bot is a **cloud cache**, and the coverage matrix means it
literally. The conversations run on SpaceXSI's servers; the directory is only
what the client happened to replicate, so history may be partial, may be
pruned, and may change underneath a scan. One `<base32>.blob` per key:
the `roster.last-roster` slice holds the bot names (its `title` field is
always empty and its `path` is a directory inside the *remote* sandbox),
and one `transcript.replicas.<uuid>` slice per bot is the session.
Entries carry no model, no token counts and no cost, so the provider
touches neither the ledger nor the cost scan — Grok Bot's contribution to
the quota axis stays exactly where it was, as Cursor's `grok_bot_weekly`
bucket. Roles are read from the transcript owner's point of view; the
mapping, including why an agent-to-agent turn stays `.user` / `.assistant`
rather than `.other`, is documented on `GrokBotSessionAdapter.message`
(agent-session-kit — see § 2.1).

Muse Code represents Meta AI; Muse, the personal agent, is the company's
second SubProvider (below). Muse Code's quota comes from `POST https://api.meta.ai/muse-code/key` with the OAuth
token `muse login` keeps in the login keychain (service
`ai.meta.dev.credentials`, account `meta`; `~/.config/muse/auth.json` holds
only the identity and says where the secret lives). The call is idempotent —
it returns the account's existing API key rather than minting a new one — so
polling it does not disturb the CLI; `MuseResponseParser` never decodes that
key. The item belongs to `muse`, so macOS asks once before Vibe Bar may read
it: background reads never prompt and report the wait as a
`credentialRejected` state, and the Meta AI settings page holds the one
user-initiated read that does (`MuseCredentialReader.authorizeKeychainAccess`).
Nothing is written back. Token usage is each `model_completed` run event —
the `goal_usage_attribution` event restates the same numbers and is skipped —
with `input_tokens` including the cached prefix and `output_tokens`
including reasoning, as OpenAI reports them. The subscription has no
per-token bill, so its cost is API-equivalent: rows are priced at the Meta
Model API's rates for the logged model (the `muse` pricing family, fed by
LiteLLM's `meta/muse-*` rows and models.dev's `meta` provider; the
`-contributor` variants are separate, cheaper rows and are never folded into
their base model). The status row reads `https://api.meta.ai/v1/status`,
Meta's unauthenticated Model API feed — it has no incident durations, so the
card shows current state and incidents with no uptime strip. For Skills,
Muse Code reads `~/.agents/skills` itself and is switched through
`~/.config/muse/settings.json`; its own `~/.config/muse/skills` belongs to
`muse skills install` and is never a write root. Meta's hosts can resolve to unreachable
addresses on some networks; the adapter uses `URLSession`'s default
configuration, which follows the macOS system proxy and hands it the host
name, and there is no per-provider proxy setting.

Muse (`ToolType.museAgent`, stored as `museAgent`) is Meta AI's personal agent
— muse.ai and the Muse Mac app, one account — and the company's second
SubProvider alongside Muse Code.
Its one Weekly bucket comes from the web app's Next.js server action
`fetchSubscriptionAction`: `POST https://muse.ai/` with `Next-Action: <id>`,
`Accept: text/x-component` and the literal body `[]`, authorised by the muse.ai
cookie jar (`hatch_sess` is the session and the one the spec requires), imported
from a signed-in browser or pasted through the shared cookie slots and sent only
to `muse.ai`. The answer is an RSC stream; `MuseAgentSubscriptionParser` takes
the first row whose JSON carries `subscription` (row numbers are not assumed).
`usage: null` or a state other than `METERED` reads as 0% with whatever reset
the server named; `percentUsed` is 0–100 and `balance`/`total` is the web app's
own fallback. The plan is the tier's name; a top-up (`topupTotal > 0`) rides on
the plan line in the provider's own words ("Additional tokens: …") because Vibe
Bar has no token-balance widget and the USD credits row is the wrong unit.
`403 {"error":"Forbidden"}` and the redirect to `auth.muse.ai` both mean "sign
in again". The action id is a per-deployment hash, so it is never compiled in:
`MuseAgentActionDiscovery` fetches the signed-in page, walks the
`static/chunks/*.js` it names and the chunks those name (two levels, ≤ 8
requests at once, file/byte/time caps, stops at the first match; the chunks are
public and fetched without cookies) for `createServerReference)("<id>", …,
"fetchSubscriptionAction")`, and `MuseAgentActionResolver` keeps
`{deploymentID, actionID, discoveredAt}` in `~/.vibebar/muse_agent_action.json`.
A refresh uses the cached id; only a missing cache or a 404 carrying
`x-nextjs-action-not-found` searches again, once, and a failed search is not
repeated for 30 minutes (a signed-out answer is not throttled). Nothing looks in
the browsers for a Muse session until the user saves one in Settings → Meta AI,
so the SubProvider stays off by default even where Meta AI is shown. Muse keeps
no model or token counts on this Mac: `supportsTokenCost` is false and it never
appears on a cost card. It has no public status page either — Meta's Model API
feed covers the developer API, not Muse — so `supportsStatusPage` is false.
Sessions are the kit's `MuseAgentSessionAdapter` (read-only), the `Muse`
harness under Meta AI.

Devin is Cognition's only SubProvider, for the `devin` CLI and the Devin
desktop app together. Quota has two sources. **Live**, once a web session is
imported in Settings → Cognition: the signed-in `app.devin.ai` page keeps its
session in Chromium localStorage (`auth1_session` → `token`, and the internal
organization id under `last-internal-org-for-external-org-v1-<slug>`), and the
page's own `GET /api/<org>/billing/quota/usage` answers with the current daily
and weekly usage as percent used, 0–100 (`hide_daily_quota` drops the daily
window). The token goes to `app.devin.ai` only. **The CLI's cache**, the
fallback: `~/.cache/devin/cli/user_status.<identity>.bin` is a JSON envelope
around the base64 `GetUserStatus` protobuf, whose `PlanStatus` (field 13)
carries the daily and weekly **remaining** percents (14, 15) and their resets
(17, 18); proto3 omits a zero, so a spent window arrives with a reset and no
percent. It is only as fresh as Devin's last run, and `queriedAt` is the
cache's own time, so without a web session the card goes stale between runs. A
live failure never hides a readable cache, and nothing poses as Devin's own
client. Usage is each
assistant row with `metadata.metrics` in the shared `sessions.db`, counted
once per `request_id` because compaction copies nodes; `input_tokens`
includes the cached prefix. Every response is priced by its model through the
pipeline (`CostUsagePricing.devinCostUSD`): the `cognition` family (LiteLLM
`cognition/…`, effort suffixes such as `-high` dropped), or the family of a
model Devin ran from another lab; a model no source lists yet stays unpriced
until one does. Status is Devin's Statuspage at `www.devinstatus.com`.

Mistral Vibe is Mistral AI's only SubProvider. Its Monthly quota comes from
the console's `billing.vibeUsage` tRPC query, authorised by the console
session cookies — `ory_session_*` (a per-deployment suffix, matched by
prefix in the cookie spec) and `csrftoken` — imported from a signed-in browser
or pasted through the shared cookie slots, the route CodexBar also uses. Only
those two cookies are sent, only to `console.mistral.ai`. The plan name comes
from the CLI's `~/.vibe/whoami_cache.json` (`chat` + `INDIVIDUAL`/`EDU`/`TEAM`
is Pro). Usage is each session's running totals in `meta.json`
(`session_prompt_tokens` includes cached); the log has no per-turn usage, so a
session is one event at its last save, and sub-agents keep their own totals.
Priced at Mistral's API rates (the `mistral` family). Status comes from
`status.mistral.ai`, a Rootly page: `/api/v1/status.json` for the page's own
state and the page HTML for the services, their 90-day bars and their uptime.
Mistral moved there from Checkly in 2026-09 and the old
`mistral-ai.checkly-status-page.com` page is still online months out of date,
so it is not a fallback.

Cost follows the model, not the plan: a subscription harness's tokens carry
the API-equivalent cost of the model that served them, from the same pricing
pipeline as everyone else, with no per-provider "not priced" treatment.

**Model names.** Display always uses the canonical vendor id —
`gemini-3.5-flash-high`, not "Gemini 3.5 Flash (High)". Route every
user-visible model string through
`UsageModelNaming.canonicalDisplayName` (and keep the raw value as a
tooltip where the surface has one). The ledger and the pricing tables
keep whatever the provider wrote, because rates are matched on those
upstream labels — canonicalize the display, never the stored value.

### ChatGPT Chat retirement

Vibe Bar tracks OpenAI subscription quota through ChatGPT Agentic (Codex).
ChatGPT Chat account detection, feature allowances, and conversation reads
are retired. The app also stops refreshing the separate quota-limits table.

`RetiredQuotaProviders` in VibeBarSyncKit is the shared list for cache and
sync consumers. The `chatgptChat` wire value and the `chatgpt-chat` catalogue
ID still identify historical quota data. The Mac and iOS quota readers omit
that account, even from an older publishing Mac. Mac publishers withdraw
the account and keep its ID in `hidden_providers` while older clients are
supported. Saved layout positions, field IDs, caches and historical samples
remain available for compatibility. The settings writer explicitly persists
`enabled: false` and `trackProModels: false` for downgrade compatibility.

Subscription balances use `ProviderExtras.subscriptionCredits` and
`SubscriptionCreditRows` once per quota source in Overview and provider pages.
Codex `credits.balance` is in native credits, outside USD alerts. Claude
`maple_sundial` (Duet weekly and nested 24-hour limit) and `iguana_necktie`
(Cloud) are in dollars. The Web session's optional `/prepaid/credits` balance
and `extra_usage` spend are in minor units. `PrepaidCredits` keeps that wallet's
three outcomes apart: a balance, an empty wallet (drawn as 0), and unread (no
figure; a failed request shows its reason, an OAuth refresh never asked). An
unread refresh keeps the last balance under its own read time
(`ProviderExtras.keepingPrepaidReading`), 401, 403 and 404 draw no failure
line, and MCP `quota.get` reports all three states as `prepaidCredits`.
Only the typed balance and promotion
snapshot enters the quota cache. Duet contributes two ordinary quota buckets,
`duet_daily` and `duet_weekly`, in `claude.duet`. Their percentages drive the
usual pace and history. Only their dollar captions come from the grant.
Privacy mode hides the amounts. Wallet balances stay separate from forecasts,
local cost and the reset inventory.

**OpenAI API balance.** `OpenAIConsoleCreditReader` reads
`/v1/dashboard/billing/credit_grants` and `…/billing/wallet` on
`api.openai.com` with a Platform `sess-` session. The wallet's USD balance
leaves grants out, so the total is the larger of it and `total_available`,
which is what the billing page shows; a negative wallet (money owed) is
shown as it is. A scheduled grant is `pending`. Grants
carry no kind: one with money left is promotional when `total_paid_available`
is 0.

- *Import from Browser.* `OpenAIPlatformBrowserLogin` reads two localStorage
  keys of `https://platform.openai.com` in Chromium profiles through
  `ChromiumLocalStorageCredentialImporter`: `oai-auth:onboard`, of which only
  `accessToken` is taken, and `oai/activeOrg`. The access token is sent once, to
  `POST https://api.openai.com/dashboard/onboarding/login`, which answers with
  the session and the organizations. It stays in memory: never on disk, in the
  vault or in a log.
- *The refresh token is never read or used.* Spending it would compete with
  the page and can sign the browser out. An expired access token asks the
  person to open platform.openai.com and import again.
- *What is stored.* The `sess-` session, in the credential vault behind
  `OpenAIConsoleCredentialStore`, with a second entry holding the organization
  id and a digest of the session it belongs to. A pasted session has no such
  entry, sends no organization header, and is never replaced on its own. Both
  entries go in one vault write, and only if nothing was pasted or cleared
  since the exchange began (`OpenAIConsoleSessionStore.revision`).
- *Exchanges are rationed*, because each may open another session at OpenAI.
  Refreshes reuse the stored one. Only a rejected billing read (401) of an
  imported session exchanges again, once, for the same organization (never
  when that is unknown); `OpenAIConsoleRenewalLimit` then waits 30 minutes,
  doubling up to 16 hours.
- *Gates.* The source's switch (`enabledConsoleCredits`), then
  `ExitRegionGuard`, before the browser is read or a request is sent. A
  failure keeps the last balance.

**GCP credits.** `GoogleCloudCreditReader` (display item `google-cloud/credits`)
reads the promotional credits of every Cloud billing account the Google account
can see. It calls the service behind `aistudio.google.com/billing`, which is
internal to AI Studio: undocumented, and it may change without notice. A failure
or an answer that no longer parses keeps the last reading and shows the error.

- *Requests.* `ListBillingAccounts`, then one `BatchGetCredits` per account,
  POSTed as JSON arrays to `alkalimakersuite-pa.clients6.google.com/$rpc/…MakerSuiteService/`.
  Fields are read by position. Amounts are `[currency, "units", nanos]` with
  zero fields left out, so a currency alone is 0. The status field (6) is 1 for
  spent credits too and is not read.
- *Sign-in.* The Gemini Web session (`GeminiWebCookieStore`), then the browsers'
  own Google cookies; Import from Browser starts with the browsers. Of the
  cookies that store keeps, only the account-wide `.google.com` ones are sent:
  the `SID`, `PSID` and `PAPISID` families, `HSID`, `SSID`. Never the
  host-scoped `OSID`, `__Secure-OSID` and `COMPASS`. `SAPISID`
  (or `__Secure-3PAPISID`) is required: `Authorization` carries Google's
  `SAPISIDHASH`, `SAPISID1PHASH` and `SAPISID3PHASH`, SHA-1 over
  `<seconds> <secret> https://aistudio.google.com`, so `Origin` must match.
  `X-Goog-AuthUser` is 0, the session's first account.
- *API key.* AI Studio gives every visitor the same browser key. It is read
  from the configuration in `https://aistudio.google.com/welcome`, which is
  public and is asked without cookies. No key on the page is a parse failure.
- *What is kept.* Cookies, key and signature stay in memory, and a session found
  in a browser is not written to the Gemini store. Billing account ids and names
  are not in the reading, and credit ids are digests. The forecast's balances go
  to `api_credit_history.json` with every other grant's.
- *Currency.* A wallet's unit is the billing account's own currency, shown as it
  is and never converted. Two currencies in one account are two wallets.
- *Gates.* The same as the other consoles: the source's switch
  (`enabledConsoleCredits`), then `ExitRegionGuard`, which cannot verify
  Google's hosts and lets the read through. Like them it is not published to
  other devices, so it has no `hidden_amounts` entry, and E-ink panels do not
  show it.

A credit with a total has no view of its own. `CreditQuotaRow` turns it into a
`QuotaBucket` whose reset is the expiry, and each card draws it with the row it
draws its windows with (`ProviderBucketRow`, `QuotaGroupCard`'s row, the misc
row). Style the row and both change. Balances sit under `QuotaGroupSection`,
the heading and separator the bucket groups use: "Subscription credits", then
one "API balance" group per account or organization, whose currencies are named
on their rows. On company cards a grant's forecast is `QuotaPaceForecast` over
its recorded balances (`APICreditForecastStore`). Without a start date it needs
a day of readings, and until then, or once the balance is a day old, the row
is a plain bar. A grant expires, so its forecast lines never say "reset"
(`QuotaForecastRow.endsAtExpiry`). Misc cards forecast
no quota, so their grants carry neither pace nor forecast.

Usage-limit reset credits are one provider-neutral model, `ResetCredits`
(`AccountQuota.resetCredits`; Codex from `/wham/rate-limit-reset-credits`,
Claude from the usage payload's `cedar_ember` block, Grok from
`ConsumerUiSvc/GetRemainingResets`). Where they are drawn is fixed. The
Overview shows a SubProvider's *inventory* only — how many credits are left and
when each expires (`ResetCreditsInventoryRow`) — never their record: which
were received or spent, and when, is not an Overview concern. The provider
page's quota card shows the inventory and the latest four lines
(`ResetCreditsRow`); the
Workbench Resets page's `ResetCreditsRecordCard` holds the whole record, folded
past `ResetCreditLedgerDisplay.collapsedLimit`; and the reset journal lists
every credit received and every spent one no refill was matched to in its one
timeline (`ResetJournalTimeline`), "≈" marking an inferred use.
Spent credits live in the history file's `redemptions` (older builds read that
key as Codex receipts, so only spent credits go there); received ones in
`resetCreditGrants`. Codex publishes receipts —
`/wham/rate-limit-reset-credits/history`, read through
`CodexResetCreditHistoryGate` only when the count moves, a window refills, or
six hours pass. Claude and Grok publish none, so a spent credit is *inferred*
(`ResetCreditEvent.inferred`) when a credit's count falls while its expiry is
still ahead — never from an expiry, never from a failed read — and Grok also
needs its weekly window to refill early in the same read. A falling count is
therefore evidence only under those terms, and the journal keeps saying which
kind of evidence it had. A credit marks a closed cycle (`creditResetAt`) when it
lies inside the interval the refill was observed in and the credit clears that
bucket: any refill within 15 minutes, and within three hours only an early
refill with exactly one credit inside — which is how cycles rebuilt from the
retired hourly timeline, with no `resetDetails`, still get their receipt.
See [docs/chatgpt-chat.md](docs/chatgpt-chat.md) for the behavior of older releases.

**ChatGPT Agentic usage breakdown.** chatgpt.com's Usage › Analytics page reads
`GET /backend-api/wham/usage/daily-token-usage-breakdown?start_date=…&end_date=…&group_by=day`
(same host, bearer and headers as `/wham/usage`): per calendar day, `attribution`
rows (`thread_source`, `turn_trigger`, `model`, `surface`, `value`),
`product_surface_usage_values` and `models` (`model`, `speed`, `credits`), in the
response's `units` (only `percent` seen). That percent is relative to the busiest
day in the requested range (the peak day's totals are 100; checked against the
live service on 2026-11-30), not a share of any quota window, so nothing reads
the values as window points: they are weights, comparable only within one
response. Ranges of 30 and 90 days are accepted.
`CodexQuotaAdapter` asks `CodexUsageBreakdownStore` after the quota read, on the
OAuth / CLI bearer path only (never a cookie); the store reads the last 30 UTC
days at most every 20 minutes per account (and again when the UTC day turns),
backs off 20 minutes after a failure, and keeps the last good copy in
`~/.vibebar/codex_usage_breakdown.json` (`LastGoodStateFile`, keyed by a hash of
the account id). A failure gives the kept copy marked `isStale` (also after two
hours), or no breakdown — never zeros, never a failed quota. The read runs in
the background with a 20-second overall deadline; the quota read waits for it at
most 5 seconds and otherwise goes on with the kept copy, which the late answer
updates for the next refresh. A cancelled or timed-out read writes nothing and
starts the back-off. Model rows use one unit per period: credits when every day
with usage lists them, else every day's attribution values.
`CodexUsageBreakdownSummarizer` builds `AccountQuota.usageBreakdown`: the weekly
window's period is every UTC day from the day the window began (`resetAt −
window`) through today — day-granular, the first day can hold the previous
window's tail — plus the last 7 and 30 days. Features fold `thread_source`
(`CodexUsageGrouping`: Chats, Subagents, Automations, Computer history, GitHub
code review, Unknown; every other source, known background jobs and new values
alike, is Other, never dropped), surfaces fold `product_surface_usage_values`
(IDEs into IDE extensions, `work_*` into ChatGPT Work), models are
`<canonical id>[ · fast]` by credits. The weekly bucket's `shares` are the
surface fractions × its own used percent, which is what the Overview legend and
`QuotaShareTable` draw; the provider page adds `CodexUsageBreakdownSection` (by
feature, by model) and MCP carries the whole summary as
`accounts[].usageBreakdown`.

### 7.2 Localization

Vibe Bar ships English and Simplified Chinese. **The strings live in one
shared repository; the app pins a tag of it and never edits a string in
this tree.**

```text
AstroQore/vibe-bar-i18n                 ← the only place a string is written
  catalog/en.json, zh-Hans.json         ← authored; named placeholders, ICU plurals
  catalog/_glossary.json                ← the never-translate list, as data
  implementations/swift/                ← VibeBarLocalization: L10n + .lproj, generated, committed
          │  pinned by tag
          ▼
Package.swift  .package(url: ".../vibe-bar-i18n.git", exact: "0.48.0")
Sources/VibeBarCore  imports and re-exports VibeBarLocalization (AppLocalization.swift)
Sources/VibeBarSyncKit  imports it where the forecast and display mode name things
Scripts/build_app.sh copies vibe-bar-i18n_VibeBarLocalization.bundle into Vibe Bar.app
```

Nothing here is generated any more: there is no `Resources/i18n`, no
`Scripts/build_localizations.py`, no `L10n+Generated.swift`. The catalogue
repository generates the Swift API and the `.lproj` directories and commits
them, so `swift build` needs no Python and no network beyond fetching the
package — same as `agent-session-kit`.

**How a call site reaches a string.** Only through the package's typed
API, re-exported by Core so every file in both targets sees it without an
import: `L10n.Common.refresh`, `L10n.Quota.Reset.in(when:)`,
`L10n.Settings.Layout.studioTitle`. Every dotted segment of a key is a
namespace and the last is the member — `settings.layout.studioTitle` is
`L10n.Settings.Layout.studioTitle` — and a key that takes arguments takes
them as named parameters **in the order the English sentence names them**.
The package's runtime (`L10nSupport`) is not public; nothing outside it can
pull a format string out as text and fill the arguments in by hand.

**Adding or changing a string is a two-repository change, in this order:**

1. In `vibe-bar-i18n`: add the key to `catalog/en.json` (with a `comment`
   saying where it appears) and to `catalog/zh-Hans.json`; run
   `python3 scripts/generate.py && python3 scripts/validate.py`; open a PR.
   The validator refuses a sentence the catalogue already has under another
   key — reuse that key, or say in the comment why it must stay separate.
2. Tag the catalogue (`vX.Y.Z`; adding a key is a minor bump, renaming or
   removing one is major and should be an addition instead).
3. Here: bump the `exact:` pin in `Package.swift`, and only then write the
   call site. `swift build` is the check that every key you use exists —
   there is no lint for a missing key because a missing key does not
   compile. `.github/workflows/bump-vibe-bar-i18n.yml` opens the pin-bump
   PR on its own when a newer tag appears; step 3 can also just be that PR.

A release of this app therefore never waits on a translation: whatever
tag `Package.swift` names is what ships, and the packaged app is proven to
resolve strings by `build_app.sh`'s launch smoke, which hides SwiftPM's
build-directory bundles before starting the app.

**Placeholders are named, plurals are ICU.** In the catalogue you write
`{provider}`, `{days}`, and `{count, plural, one {…} other {…}}` — never
`%@`. The generator converts to positional specifiers on the way into
`.strings`, and plurals into `.stringsdict`. A placeholder declared `int`
is formatted with no locale and no grouping — right for a count, wrong for
an amount or a year: those are `string`, formatted at the call site through
`AppLocale`, which is also why there is no `double`.

**What is translated, and what is not.** § 7.1 governs it and the
catalogue's `_glossary.json` encodes it (CI there rejects a glossary term
as a value). Company, SubProvider, harness, product and model names, MCP
tool names, every JSON key and contract value, file paths and `SafeLog`
output are **identifiers**: written exactly as that file spells them, in
every language. Labels, captions, buttons, tooltips, empty states and
error copy are translated. The awkward middle — "Weekly", "5 Hours", "All
Models" — is resolved by keeping the *contract* value English and
translating the *shown* label through `QuotaGroupLabelLocalizer`, whose
table is exhaustive rather than pattern-matched so that "Weekly Fable"
cannot be half-renamed.

That localizer has to be applied **wherever a displayed label is
composed**, not only where a group heading is drawn. `Lane.label` builds
"Anthropic · Claude · Weekly" out of four fields at three different
levels: L1 company and L2 SubProvider are names and stay as their owners
spell them, while the L3 group and bucket may be generic window words —
and a verdict that reads "… Weekly 有 1 次補額後超過一半未使用" has an
English word in the middle of a Chinese sentence. A bucket named after a
model (`Sonnet`, `Fable`) is not in the table and comes back untouched,
which is the whole point of the table being a list rather than a rule.

`Scripts/lint_localization.py` holds the list of files that have been
through the pass and fails on a user-facing literal in one of them that
does not go through `L10n`; `LocalizationLintTests` runs it on every
`swift test`. It reads the glossary from the package checkout SwiftPM
makes (`.build/checkouts/vibe-bar-i18n/catalog/_glossary.json`), so a
`swift build` has to have run first. **Add a file to that manifest when
you migrate it**, and add a name to the catalogue's `_glossary.json`
rather than inventing a per-file exception — `ALLOWED` is empty on
purpose.

It scans with a small Swift lexer, not with regexes over a line, and the
difference is the whole point: a pattern anchored to "a literal
immediately after a known initializer" misses a ternary inside the
argument (`Label(busy ? "Importing…" : "Import now", …)`), a helper this
codebase wrote itself (`sectionLabel("REAL TOKENS")`), and an argument
that wrapped onto the next line — all three of which shipped past the
first version while three files were declared clean. The lexer tracks the
enclosing call and the argument label, the label-producing helpers are
*derived from the source* so the list cannot go stale, and
`IDENTIFIER_ARGUMENTS` keeps `systemImage:` and `.tag()` out of it. A
lint that is trusted and wrong is worse than no lint, so the scanner has
its own fixture test (`--scan`).

**Dates, times and numbers have no catalog — they have a locale.**
Everything the user reads formats against `AppLocale.current`, which
follows `AppSettings.language`. `Locale.current` is the *system's*
language and is therefore wrong: a user reading the app in Chinese on an
English Mac got "Merged May 9, 2026" in the middle of a Chinese line.
Use `AppLocale.string(_:template:)` with a CLDR skeleton (`"MMMd"`, not
`"MMM d"` — a fixed pattern hardcodes an English month name and word
order), `AppLocale.string(_:dateStyle:timeStyle:)`,
`AppLocale.relativeDateTimeFormatter()`, `AppLocale.number(_:)`, or
`.locale(AppLocale.current)` on a `FormatStyle`. The lint fails a raw
`DateFormatter()`, `RelativeDateTimeFormatter()`, `.formatted(date:)`,
bare number style, or `Locale.current` in a migrated file.

A *reset* time is the one date shape with a table of its own:
`ResetTimeFormat` (`Sources/VibeBarCore/Utilities/`) names the component
sets a reset time may be drawn in and derives each one's skeleton, and
`ResetCountdownFormatter.absoluteTime` is its only reader. Every surface
that draws a reset — popover rows, quota cards, upcoming resets, misc
providers — takes the default, `.automatic`, which prints a bare time
while the reset is still today and the weekday, date and time after
that. A composed menu-bar block overrides it per block through
`MenuBarToken.Style.resetFormat`. Add a component set there rather than
a skeleton at a call site: that scattering is why some reset times named
a weekday and most did not.

The opposite rule holds for anything that is *not* read by a person:
wire formats, parsed payloads, cache keys and backup filenames stay
pinned to `en_US_POSIX`. A date that changes shape with the user's
language is a corrupt file, not a translated one. Core's adapters and
stores already do this; do not "fix" them.

**Never store a localized string.** Derive it. A `let` filled in at
build time, or a `@State` seeded once, outlives a language change: the
reset-history verdict was cached behind a key made of the inputs, the
axis, the window and the hour — none of which moves when the user picks
another language — and stayed in the old language on screen until the
data changed. The fix is a computed property, not a wider cache key: a
memo that has to enumerate every global its value secretly depends on
will miss the next one. Keep every localized string on a cached type
computed and the memo only ever has to know about data.

**Language selection.** `AppSettings.language` is `.system` (the
default), `.english`, or `.simplifiedChinese`; the raw value of an
explicit case is also its `.lproj` name. `SettingsStore` mirrors it into
`AppLocalization` on every assignment and once at load, and
`AppLocalization` resolves the language with the app's own rules and
hands the answer to the package through `L10n.localeOverride` — always
explicitly, because the package's own system matching is looser (a bare
`zh` would find `zh-Hans`). A change takes effect with no relaunch — the
same assignment publishes to every `$settings` subscriber. The picker is `LanguageSettingsSection`, mounted in the
System settings section and again at the head of the setup assistant's
first step, before any prose the reader may not be able to read. `.system` is resolved by matching `Locale.preferredLanguages`
on language *and script*, so a per-app choice in System Settings and
`-AppleLanguages` both work, and a `zh-Hant` reader is deliberately not
served `zh-Hans`.

**Bundle plumbing.** The catalogue's `.lproj` directories live in the
package's resource bundle, `vibe-bar-i18n_VibeBarLocalization.bundle`.
`Scripts/build_app.sh` copies that bundle into `Vibe Bar.app/Contents/
Resources` and copies its `.lproj` directories beside it — restoring the
conventional `zh-Hans.lproj` spelling that SwiftPM lowercases — because
`CFBundleLocalizations` in `Resources/Info.plist` plus those directories
are what put Vibe Bar in System Settings › Language & Region ›
Applications. The package's `L10n` looks in `Bundle.main` first, then in
that copied bundle, and only in a source build or a test host in
`Bundle.module` — SwiftPM's accessor traps once the build directory it
names is gone, which is every installed app. `LocalizationCatalogTests`
holds `AppLocalization.supported`, `AppLanguage` and `Info.plist` to the
languages the package actually ships.

## 8. Privacy & Source-Content Rules

These apply regardless of who you commit as. The repo is public
AGPL-3.0-only — every commit, file, and diff is visible to the world.

What is **not** allowed in any commit:

- Personal emails, real org UUIDs, OAuth tokens, or session cookies
  inside source files, tests, fixtures, or log strings.
- `/Users/<name>` paths or machine hostnames in fixtures, examples, or
  output. Use `/Users/example/...` and synthetic JWTs.
- Logging raw credentials or email addresses. Route through
  `SafeLog.sanitize` and `EmailMasker`.
- Persisting OpenAI / Claude Web cookies, session keys, or resolved
  organization IDs in plaintext. Use the single Vibe Bar-owned credential
  Vault; keep logical service/account keys inside its payload and do not
  create a new physical Keychain item per secret;
  `~/.vibebar/cookies/` is migration-only.
- Re-enabling the app sandbox in `Resources/VibeBar.entitlements`
  *without coordinating the misc-providers feature first*. Vibe Bar is
  unsandboxed on purpose (see § 6) so the browser-cookie importer and
  AntiGravity local probe can work. If you genuinely need the sandbox
  back (e.g. for a MAS fork), pair the entitlement change with a
  documented deprecation of those features.

That is a source-content rule. It applies to what you commit, not to
who you commit as.

### 8.1 Commit identity

Use your own git identity. Vibe Bar is open source under AGPL-3.0 and
the git log is public, so contributor names and emails will be visible.
If you don't want your personal email in the public history, configure
GitHub's privacy email (`<id>+<login>@users.noreply.github.com`) for
this repo:

```sh
git config --local user.name  "Your GitHub Name"
git config --local user.email "<id>+<login>@users.noreply.github.com"
```

That keeps commits attributed to your GitHub profile without leaking a
personal mailbox. `Co-Authored-By:` trailers are still welcome when
more than one human or agent shaped a commit.

## 9. Pull Request Workflow

The repository is `AstroQore/vibe-bar` on GitHub. Default branch is
`main`. A contribution is licensed under the licence of the directory it
changes: Apache-2.0 for `Sources/VibeBarSyncKit/` (the sync kernel shared
with other clients, see its `LICENSE`), AGPL-3.0 everywhere else. Keep code
moving between the two in mind: only move code into the kernel that may be
offered under Apache-2.0.

### 9.1 Branch and worktree rules

All maintenance work starts from an up-to-date `main`, then moves onto a
topic branch. Do not commit directly on `main`, and do not push directly
to `main` unless AQ explicitly asks for an emergency direct push.

Use short, descriptive branch names with a conventional prefix:

- `feat/<short-topic>` for new user-facing behavior.
- `fix/<short-topic>` for bug fixes.
- `docs/<short-topic>` for documentation-only changes.
- `test/<short-topic>` for test-only changes.
- `refactor/<short-topic>` for behavior-preserving restructuring.
- `release/<version-or-topic>` for release-prep branches.

Commit subjects still follow this repo's normal style: imperative,
plain-English, and no `feat:` / `fix:` / `chore:` prefix. The prefix is
for branch organization only.

Because multiple local AI agents may work in this checkout at once,
prefer creating a separate Git worktree for non-trivial changes:

```sh
git checkout main
git pull --ff-only origin main
git worktree add ../vibe-bar-<short-topic> -b <prefix>/<short-topic> main
cd ../vibe-bar-<short-topic>
```

If the user did not explicitly mention worktrees, do not stop just to
ask. Pick the safer path and keep moving: use a worktree when parallel
work, a dirty checkout, or a long-running branch would make isolation
useful; for tiny single-agent changes on a clean checkout, an in-place
topic branch is acceptable.

### 9.2 End-to-end PR flow

```sh
# 1. Branch from main
git checkout main
git pull --ff-only origin main
git checkout -b <prefix>/<short-topic>

# 2. Make your change. Keep edits scoped to the topic.

# 3. Verify locally — all of these must pass before pushing.
swift build
swift test
./Scripts/build_app.sh release
codesign -d --entitlements - ".build/Vibe Bar.app"

# 4. Commit with your own identity.
git add <files>
git commit -m "<imperative subject line>"

# 5. Push the branch.
git push -u origin <prefix>/<short-topic>

# 6. Open the PR.
gh pr create --base main \
  --title "<imperative subject line>" \
  --body  "$(cat <<'EOF'
## Summary
- <one-line bullet>
- <another bullet>

## Test plan
- [ ] swift test
- [ ] ./Scripts/build_app.sh release
- [ ] manual smoke test (describe what you clicked / observed)
EOF
)"
```

Do not replace the PR flow with a direct push to `main`. Push the topic
branch and open a PR against `main`.

### 9.3 Required local checks before pushing

| Check                                                         | Why it must pass                                              |
| ------------------------------------------------------------- | ------------------------------------------------------------- |
| `swift build`                                                 | Compiles cleanly under Swift 6.2 / macOS 26.                  |
| `swift test`                                                  | Core logic regressions are blocked.                           |
| `./Scripts/build_app.sh release`                              | The user-facing bundle still assembles.                       |
| `codesign -d --entitlements - ".build/Vibe Bar.app"`          | Entitlements plist is empty (no `app-sandbox`) — see § 6.    |

If you cannot run one of these (no macOS host, no Xcode, etc.), say so
explicitly in the PR description instead of skipping the checkbox.

### 9.4 Commit message style

Match what `git log` shows on `main`:

- Subject line is imperative, ≤ 70 characters, no trailing period.
- No type prefixes (`feat:`, `fix:`, `chore:`). Just write the change.
- Body wraps at ~72 chars, explains *why* and any non-obvious *how*.
  Skip the body for trivial changes.
- Mention `Co-Authored-By:` trailers at the end if you collaborated.
  Use the **runtime agent's** trailer — detect from your harness, don't
  guess a model name from product branding or stale examples:

  | Agent | Trailer |
  | --- | --- |
  | Claude Code | `Co-Authored-By: Claude <runtime model name> <noreply@anthropic.com>` — e.g. `Claude Opus 4.8 <noreply@anthropic.com>` |
  | Codex | `Co-Authored-By: Codex <noreply@openai.com>` (read `commit_attribution` from `~/.codex/config.toml` if present) |
  | Grok Build (Cursor) | `Co-Authored-By: Grok Composer 2.5 Fast (xAI) <noreply@x.ai>` |

Example:

```text
Tint provider brand icons via SwiftUI color scheme

ProviderBrandIconView passed NSColor.labelColor without an NSAppearance,
so the dynamic color resolved against whatever appearance happened to
be current when the off-screen NSImage rendered. Forward the matching
.darkAqua / .aqua appearance so labelColor resolves correctly.

Co-Authored-By: Claude Opus 4.8 <noreply@anthropic.com>
```

### 9.5 After the PR is open

- CI may run additional checks. Address any failures.
- A maintainer may request changes. Push follow-up commits to the same
  branch — do not force-push unless asked, and never force-push `main`.
- Squash vs. merge is the maintainer's call; structure your commits so
  either works.

## 10. Common Build/Run Failures

- **`error: unable to find Xcode-select`** — Xcode is not installed or
  `xcode-select` points at CommandLineTools. Run
  `sudo xcode-select -s /Applications/Xcode.app`.
- **`Vibe Bar.app is damaged and can't be opened`** — Gatekeeper
  rejected the ad-hoc signature. Right-click → Open the first time, or
  `xattr -d com.apple.quarantine ".build/Vibe Bar.app"`.
- **`The application can't be opened because the macOS version is too
  old`** — the deployment target is macOS 26. Older systems are not
  supported.
- **`swift test` failures referencing fixtures** — fixtures live under
  `Tests/VibeBarCoreTests/Fixtures/`. They use `/Users/example/...`
  paths on purpose; do not "fix" them to your own home path.
- **The `.app` launches but Codex/Claude show as logged out and all
  numbers are zero** — usually a leftover sandbox container from an
  older build is intercepting reads. Confirm with
  `ls ~/Library/Containers/com.astroqore.VibeBar/Data/ 2>&1`; if the
  directory exists, `rm -rf ~/Library/Containers/com.astroqore.VibeBar/`
  and relaunch. If the symptom persists, see **§ 6. Home Directory**
  for the grep recipe to confirm every call site uses
  `RealHomeDirectory`.
- **The app runs but no menu-bar item ever appears** — on macOS 26 this
  is usually not our bug. Control Center keeps a per-bundle-id menu-bar
  allow-list in `trackedApplications` inside
  `~/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter.plist`.
  When an app the user hid from the menu bar keeps a stale reference to
  `com.astroqore.VibeBar` in its `menuItemLocations`, Control Center
  applies *that* app's `isAllowed = false` to us. Run
  `python3 Scripts/fix_menu_bar_allowlist.py` (dry run; `--apply` to
  fix) — it needs Full Disk Access for the terminal. The state survives
  reboots, our own toggle in System Settings > Menu Bar still reads as
  on, and flipping that toggle does nothing, so none of the obvious
  checks disprove it.

  Confirm before chasing our code: build a throwaway `.app` with a
  different `CFBundleIdentifier` and the same status-item code. If the
  copy appears and `com.astroqore.VibeBar` does not, the block is
  external. `MenuBarBlockWatchdog` keeps probing even when alert presentation
  was suppressed; Settings › Menu Bar Health exposes the live probe, the
  Control Center dry-run, alert toggle, and repair/re-registration path.
  `window.screen` is **not** the signal to key on (a blocked
  window still reports a screen) — the signature is a window left at
  `NSStatusBar.thickness` (22) while every screen's bar is taller,
  with occlusion missing `.visible`. It relapses whenever Control
  Center rebuilds those mappings.

## 11. Implementation Rules That Have Bitten

- **A quota cycle shorter than its stated window is usually real, not a
  bug.** Several buckets refill far more often than the window they
  report: two Codex weeklies have a *median* observed gap of 57 hours
  against a 168-hour window, and 62-71% of their cycles come in under
  half of it. Buckets that do follow their window (`claude_gpt_weekly`,
  `gemini_weekly`, `weekly_fable`) sit at 166-168 hours, so the two
  cases are easy to tell apart with data and impossible to tell apart by
  reading the code.

  This has already caused one wrong fix. `SubscriptionWindowSample`
  moves `windowStart` forward on every observation of a rolling window
  and stops when the cycle closes, which *looks* like it must leave a
  stale value behind, and reconstructing the start from
  `rawWindowSeconds` looks like the obvious repair. Measured against the
  interval between observed refills, the stored start is right for
  86-100% of cycles on every bucket; the reconstruction managed 14% on
  the worst. **Do not "fix" a short span without measuring first** —
  `QuotaPaceForecast.historicalRemainingUsage` derives each observation's
  progress from that span, so inflating it to the nominal window
  misplaces every comparison.

  The corollary worth building on: a cycle whose observed interval
  disagrees with the nominal window is an *event* — an off-schedule
  refill — and is worth recording and showing rather than smoothing
  away.

- **An early refill comes in two shapes, and they mean opposite
  things.** When a bucket refills before its window is up, the provider
  either moves the next reset out to a full window from the refill (the
  clock restarts, so a whole window lies ahead and the extra capacity is
  usable) or leaves the next boundary where it was (less than a window
  remains, so the refill is easier to waste than to spend). Both are
  decidable from what is already recorded: compare the reset the new
  cycle reports against the refill time plus the window, and against the
  reset the old cycle was carrying.

  Over ~600 real boundaries in a 50-day window the two are not evenly
  spread — OpenAI's weekly buckets restart the clock in 85% of cycles,
  Anthropic's ran on schedule 128 times out of 128, Grok showed one of
  each — but **do not turn that into a table of provider habits.** The
  observation window only covers what the timeline retained while the
  app was running, so "never seen" is not "never happens", and a bucket
  that changes behaviour should be described correctly without a code
  change. Classify per cycle from the observations.
- **A localized string is not a format string you may hand-fill.** The
  catalog spells its arguments by name (`{days}`); the *generated* API
  (`L10n.Quota.resetIn(duration:)`) is the only way into it from the App
  target, because the positional order Foundation wants differs per
  language. Two traps that have already been paid for: a plural mixed
  with other arguments must position its variable (`%2$#@count@`) or
  Foundation counts the wrong argument and every count reads as plural,
  and an `int` argument is grouped by the locale, so a year renders
  "2,027" — years, versions and ids are strings. A localized string is
  also never *stored*: parked in a `let` or a `@State` it survives a
  language change behind any cache key that only knows about data — and
  that includes a `DateFormatter` in a `static let`, which keeps the
  language it was built in. Format dates and numbers through `AppLocale`,
  which memoizes on the resolved language so a change is a miss rather
  than something to invalidate. Full rules in § 7.2.
- **JSONL scanning must be O(n).** See
  `CostUsageScanner.forEachJSONLLine`. Use a moving cursor, not
  `removeSubrange`.
- **A Codex `token_count` is not the end of the request it reports.**
  Request speed and first-token time (`UsageRequestTiming`) come from the
  logs' own line timestamps. In a Codex rollout, when a response calls a
  tool, the tool runs and its output — the *next* request's opening line —
  is written before the `token_count` of the request that called it. Timing
  to the `token_count` counted tool execution as generation (a median of
  ~17 tok/s on real rollouts) and left the next request without a start;
  `CodexRequestTimingTracker` ends a request at its last model item or
  `token_usage_record` instead. Lines the usage parse skips are probed from
  their bytes (`JSONLLineProbe`), never JSON-parsed, so the scan stays as
  cheap as it was.
- **Codex `total_token_usage` is a thread counter, not a file counter.**
  A thread resumed into a new rollout file, a fork, and a reused guardian
  reviewer all start their file with the counter already carrying every
  earlier request; differencing from the file's first snapshot counted
  that history again (#460). The cost scan reads each request from
  `token_count.info.last_token_usage` and falls back to the counter's
  growth only without one; a re-sent snapshot (same total, or the same
  `(total, last)` again from one `rate_limits.limit_id`) adds nothing, and
  a thread-spawned subagent's copied parent lines (below
  `subagent_history_start_ordinal`, never for guardians) are a baseline
  only — `CodexUsageTracker`. A parser correction like this one is
  carried through every store that holds its output, each with its own
  one-time marker: `CostUsageScanner.codexParserVersion` re-reads Codex
  rollouts only (stamped after a complete pass with no unreadable file);
  the ledger replaces a re-ingested rollout's rows as a set (Codex rows
  carry the rollout's `fileKey` in `source_key`) and dropped the pre-key
  rows once (`codex_thread_counter_v1`); and `cost_history.json` —
  max-merged, so a re-scan can never lower it — replaces the recent
  Codex days on the first complete scan after
  `historyCorrectionVersion` 3. "Complete" is explicit, never inferred:
  the scan hands `CostSnapshot.scanCoverage` over, with `isComplete` set
  by the same rule as the parser-version stamp and the days its rollouts
  spanned; a covered day the scan found empty is removed, a day no read
  rollout reaches keeps its value, and an incomplete pass leaves the
  correction pending. Days already folded into ledger rollups
  or older than the window keep their old values: nothing is left to
  recompute them from.
- **The ledger replaces rows per source.** Every local harness except
  Claude is in `UsageEventLedger.sourceReplacedTools`: each row carries
  its source's stable identity in `source_key` (Codex: the rollout's
  canonical path; Grok Build: the session id; Mistral Vibe: the session
  directory's name; Devin: each session of the one database; AntiGravity,
  Muse Code and Gemini CLI: the file — the telemetry log and each chat
  file are separate sources), and after a source's batch is written,
  `deleteSourceRowsMissing` deletes that source's rows the batch no
  longer produced. It is scoped to the batch's tool and sources, to rows
  above the detail floor, and never reaches a row older than the
  scanner's retention cutoff (`UsageEventFileBatch.retainedSince`); it
  runs in the ingest transaction and looks rows up through the partial
  index `usage_events_source_idx (tool, source_key) WHERE source_key IS
  NOT NULL`, built off the main thread in `optimizeStorage`. Unchanged
  rows keep their ids. So a parser correction replaces the rows it got
  wrong instead of adding to them — a new scanner must give its batches a
  source identity that survives the harness's own renames, and a scanner
  that cannot read a source must emit nothing for it (an empty batch says
  "this source is now empty"). Claude keeps its (session, message,
  request) key; Cursor keeps its per-event `cursor-event-v1` identity,
  because its batch is a window of an account ledger, not a whole source.
- **Grok Build usage is `turn_completed.usage`, never `_meta.totalTokens`.**
  `_meta.totalTokens` is the context size at a model call: it falls back
  whenever the session compacts, and differencing it (the old rule)
  counted context re-sends as usage, missed the cache split, and read
  the `turn_completed` line — `_meta` without `totalTokens` — as a zero.
  Each `turn_completed` is the turn's own total: one event per model in
  `modelUsage`; `inputTokens` holds the cache reads and writes, so fresh
  input is what is left; `outputTokens` already holds the reasoning. A
  repeated `(eventId, model)` counts once, and a fork counts only lines
  from its `summary.json` `created_at` on. The cost is Grok's own
  `costUsdTicks` (1e-10 USD), stored with `cost_source = 'reported'` and
  never repriced; only a turn without it is priced from the table. A
  turn that errored has no `usage` and costs nothing. Logs from before
  Grok CLI wrote usage on `turn_completed` count nothing.
- **AntiGravity's `.db` fields are a split, not addends.** Field 3 is the
  whole output with the thinking in it — fields 9 and 10 are its
  reasoning and visible parts — and field 5 is the request's own cache
  read (it falls back to 0), not a running pool. Output is field 3 alone
  (9 + 10 only when 3 is missing); cache read is field 5 as it stands
  (`antigravityDBParserVersion` 4).
- **Mistral Vibe has no per-turn usage.** `meta.json` holds running
  session totals and `messages.jsonl` neither usage nor timestamps, so a
  session is one event, replaced as a set, dated at its `start_time` —
  the one date that does not move as the session grows. Dated at its
  last save, a session that crossed midnight moved days and the cost
  history's max-merge kept both.
- **A folded Mistral Vibe day keeps moving.** A session is one event
  dated at its start that grows while it runs, so the ledger keeps each
  session's share of a folded day (`usage_source_rollups`, for
  `UsageEventLedger.foldedSourceTools`) and moves the rollup by the
  difference on every re-read. A `meta.json` that is valid but has no
  totals yet, no date, or a start before the retention cutoff is
  `.unusable`: nothing is emitted, so the session's rows stay.
- **Codex counts `token_usage_record`, priced at the thread's tier.** A
  response with a usage record is counted from it, one per `response_id`
  (a response whose record has no `token_count` after it — a turn that
  ended, a compaction — was missed); a `token_count` no record reports
  (same input / cached / output) still counts, so rollouts that record
  only some turns lose nothing (`codexMergeUsage`). In a rollout that
  records usage, a `token_count` written before the file's first
  `task_started` is the state a resumed thread carried in and is dropped
  before any pairing, so it can never take a later response's record. The tier is the thread's own:
  `thread_settings_applied.thread_settings.service_tier`, then
  `turn_context`, then a per-request field. A request no line names a
  tier for is stored with no tier (undetermined) and priced at the
  standard tier — `config.toml` is never consulted for history.
- **Claude.** Cache writes are split by lifetime
  (`usage.cache_creation.ephemeral_5m_input_tokens` /
  `ephemeral_1h_input_tokens`); a one-hour write is billed at twice the
  input rate, a five-minute one at the table's `cacheCreation`; a log
  with only the total is all five-minute. One response is one
  (message id, request id) across sessions — a resumed, forked or
  compacted session repeats the messages it carried over — so the ledger
  key has no session in it (`claudeDedupeKey`, preference order unchanged)
  and old rows were re-keyed in place (`claude_message_key_v1`).
- **Long-context tiers bill the whole request.** Claude, Gemini and
  Grok rows with a `thresholdTokens` move every component to the
  above-threshold rates once the request's whole prompt (fresh input,
  cache reads and writes) is over it (`CostUsagePricing.isLongContext`),
  as Codex already did — not only the tokens past it.
- **AntiGravity is priced from the real lists.** Its label (`Gemini 3.8
  Flash (High)`) names a Gemini or Claude row once the effort suffix is
  dropped (`antigravityPricing(for:)`); a model no list knows stays
  unpriced. Its databases are read through `LiveSQLiteReader` (read-only,
  replaying but never checkpointing the `-wal`) and fingerprinted with
  their `-wal`, so turns not yet checkpointed count.
- **Gemini CLI's two sources.** Chat files are authoritative; a telemetry
  request whose `session.id` a chat file holds is dropped, and the set of
  covered sessions is folded into the telemetry batch's fingerprint
  (`geminiTelemetryFingerprint`), so a chat file that appears later
  re-ingests the unchanged log. The covered set is kept in Gemini's scan
  cache (`coveredSessions`) and only grows: a chat file that is deleted
  keeps its ledger rows, so its sessions' telemetry is not counted again.
  Gemini reports `scanCoverage` too, and its chat discovery feeds
  `DiscoveryOutcome`.
- **Request status.** `usage_events.status` is `succeeded` / `failed` /
  NULL (unknown), set only where the log says: Grok's
  `turn_completed` with `stop_reason: "error"` (failed, no usage) and its
  counted turns; Claude's `isApiErrorMessage` (failed) and its counted
  responses. Codex logs no request failure (`turn_aborted` is a user
  interruption), so it and the rest stay unknown. A failed request has
  no tokens and costs 0; it is left out of every total and request
  count, reported as `UsageSummaryMetrics.failedRequests` (detail rows
  plus the rollups' `failed` column, so folding keeps the count), and
  listed with `UsageQueryFilter.statuses` (`statuses` on the MCP usage
  tools) — individually only inside the detail window. `statuses` narrows
  only the listed rows (`requestPage`, the export) and `failedRequests`
  (0 when it leaves `failed` out); every total, breakdown and trend counts
  the requests that did not fail whatever it says. The Usage page's "Failed
  only" switch lists them, marked in red, and says how many more sit on
  folded days (`UsageLedgerDashboardFacts.failed`, `Hero.failedRequests`). A pricing
  revision that prices a folded Mistral Vibe share moves its rollup by
  the same amount, so a later re-read subtracts what the rollup holds.
  `VIBEBAR_TEST_IGNORE_PRICING_CACHE=1` (debug builds) runs the tests as
  a machine without a refreshed pricing cache does — the way CI runs;
  a test that needs a model the bundled `pricing.json` lacks pins its
  rates with `PricingResolver.testOverride`.
- **Second-batch markers.** Ledger: `mistral_vibe_folded_share_v1`
  (rebuilds Mistral rollups to learn the shares), `devin_session_key_v1`,
  `gemini_dual_source_v1`, `codex_usage_record_v1`,
  `request_status_v1:grok`, `claude_message_key_v1`, and
  `pricing_rules_v2` (forgets the pricing revision so every row is
  repriced once). Scan cache: `codexParserVersion` 2, `grokParserVersion`
  2, `claudeParserVersion` 1. `cost_history.json`
  `historyCorrectionVersion` 5 queues Codex, Claude, AntiGravity and
  Gemini CLI for a recent-day replacement on their first complete scan
  (Claude and Gemini now report `scanCoverage`; Claude's projects
  discovery feeds `DiscoveryOutcome` like the others).
- **Third-batch markers.** Ledger: `codex_record_tier_v1` (a usage
  record takes the tier its paired `token_count` named;
  `codexParserVersion` 3) and the `usage_daily_rollups.cache_creation_1h`
  column (added with the other columns after every table rebuild), which
  keeps a folded Claude day's one-hour writes for a later repricing. Scan
  cache: `noQuotaHarnessParserVersion` 1. A session read with nothing
  left to count still sends its batch under the session's own source
  (`noQuotaHarnessSourceKey`, `mistralVibeUnifiedSourceKey`), so its old
  rows are replaced by nothing. A Mistral Vibe legacy session is skipped
  only once its `unified/<id>` copy was read this pass (the unified
  sessions are read first); its old rows are then cleared once by an empty
  batch under `mistralVibeSupersededFingerprint`. A unified copy that is
  found but not read — no fingerprint, or no running total in its
  snapshot — leaves the legacy copy counted and the pass incomplete.
  Remote: an AntiGravity fact's `output` (field 3) already includes its
  `reasoning` and `tool` parts, so `RemoteUsageLedger` counts it once.
- **Corrections of this release, and their markers.** Scan cache:
  `grokParserVersion` and `mistralVibeParserVersion` (both in the
  per-tool `parserVersion` slot) and `antigravityDBParserVersion` 4
  re-read only their tool, stamped after a complete pass with nothing
  unreadable. Ledger, each in its own transaction on the actor before
  the first ingest: `grok_turn_usage_v1`, `mistral_vibe_session_v1` and
  `antigravity_fields_v1` drop the tool's rows without `source_key` and
  its fingerprints; `source_key_backfill_v1:{muse,devin,gemini}` drop
  only fingerprints, so their rows adopt a source in place. Grok and
  Mistral Vibe also set `rollup_rebuild_pending:<tool>` when they have
  rollups: until a complete pass (`CostUsageEventSink.scanPassFinished`
  with every batch ingested) the tool's detail is not folded, events on
  folded days are staged per source in `usage_rollup_rebuild`, and then
  each day the logs still cover replaces its rollups; days no log covers
  keep theirs. "Covers" is the folded days a source spans, first event to
  last write, so a covered day the corrected parse left empty (a Mistral
  Vibe session's old end day) loses its old total. A rebuild replaces
  only rows of the tool's own harness (`grokBuild` / `mistralVibe`, and
  the pre-dimension `''`): Cursor and Grok Bot rows that sit under
  `tool = 'grok'` with their own harness are never touched. Known limit:
  Cursor history folded under `grok` by v1.3.0-dev.30 (2026-08-17, before
  the harness dimension existed) carries Grok Build's harness, so a Grok
  day is left exactly as it was when it falls in the window that build
  could fold (up to `UsageEventLedger.cursorUnderGrokLastFoldedDay`,
  2026-08-01) or when its Grok Build rows hold a model Grok Build never
  reports (not `grok…`). Every later Grok day is Grok Build's alone and is
  rebuilt. An AntiGravity `.pb` conversation the language server could
  not be asked about, like a locked `.db`, makes the pass incomplete. A
  Devin scan cache from before session sources (`devinParserVersion` 1,
  in `parserVersion`) is re-parsed once. A source that is gone keeps its rows in every harness — a
  deleted log file sends no batch, and a session deleted from Devin's
  `sessions.db` is simply not in the database's batch; only a source
  that is read and comes back changed or empty is replaced. Grok sessions
  are read oldest-created first, so a turn shared by a fork or a restored
  session always stays with the session that had it first. `cost_history.json` `historyCorrectionVersion` 4 replaces
  every covered day of Grok's and Mistral Vibe's retained history on
  their first complete scan (`pendingFullHistoryReplacements`; their
  coverage is untracked in age) and AntiGravity's recent days
  (`pendingRecentDayReplacements`), by the same rule as Codex's v3:
  reported days replace, covered days found empty are removed, days no
  surviving source covers stay. Completeness has one source of truth,
  `CostSnapshot.scanCoverage` (filled through
  `CostUsageScanner.ScanCoverageRecorder`): `CostHistoryStore` reads it,
  and `CostUsageScanner.scan` hands the same `isComplete` to the ledger's
  `scanPassFinished`. A Grok session without usage covers no day, so a
  day only pre-usage logs remember keeps its stored total. Discovery
  counts too (`CostUsageScanner.DiscoveryOutcome`): a directory that
  exists but cannot be listed makes the pass incomplete, leaves the
  parser version unstamped and the cache unpruned; a root that does not
  exist (harness not installed) and an entry that vanished mid-walk do
  not.
- **Avoid `TimelineView(.periodic(...))` in deep view trees** that may
  be eagerly instantiated. Scope live timers to the visible surface.
- **New persistent state** goes through `VibeBarLocalStore` and lives
  under `~/.vibebar/`. Do not write to `~/` directly from new code. The
  only exception is the skills write allow-list in § 7, and it is
  reached exclusively through `SkillSyncEngine`,
  `SkillHarnessConfigManager`, and `SkillsService`.
- **Every user-facing Settings control must round-trip through
  `AppSettings`.** Add its Codable key, a backward-compatible decode default,
  and a round-trip test. Migrations must be one-time and evidence-based; never
  rewrite a currently selectable value (such as a refresh interval) on every
  launch.
- **A URLSession request timeout is an idle timer, not a deadline.**
  `timeoutIntervalForRequest` fires only when *nothing* arrives for that
  long, so a slow trickle holds a download open forever. Anything a user
  waits on needs a wall-clock budget of its own
  (`timeoutIntervalForResource`, or a deadline recomputed across
  retries — see `SkillRepoFetcher.maxWallTime`) **and** a way out:
  `BoundedDownloader` fails with `CancellationError` when its task is
  cancelled. A long-running action in a view model should hold its
  `Task` so the button can become Cancel, and should say what it is
  doing while it runs.
- **Mini-window geometry stays in `mini_window_geometry.json`.** Do not
  fold it back into `AppSettings` — every settings write fans out to
  every Combine subscriber.
- **Keep the two naming axes intentionally separate.** Quota surfaces
  speak company / SubProvider / quota group; usage and cost surfaces speak
  the local harness that produced the sessions. The tables, the source-of-
  truth types, and the model-name rule are in § 7.1 — read it before
  adding a provider label to any list.
- **Keep the two pace systems intentionally separate.** The core-provider
  surfaces (ChatGPT/Codex, Claude, Gemini Web, AntiGravity, and Grok) may use
  `QuotaPaceForecast` and reset-cycle observations. Misc provider cards must
  retain the legacy elapsed-time `UsagePace` reserve/deficit calculation and
  `PaceMarkerCapsule`; do not route Misc through the personal forecast model
  unless AQ explicitly asks to change that product boundary.
- **Gemini Web quota requests are learned, not guessed.** Keep normal refresh
  on the lightweight URLSession replay path using the persisted, non-secret
  usage recipe. If Google rotates the private batchexecute rpcid or argument,
  the App-layer hidden usage WebView must observe the page's own request,
  verify the two-bucket payload against rendered percentages, persist only the
  recipe, and immediately return that quota. Do not substitute an unrelated
  Google rpcid from search results, persist response bodies/cookies, or route
  Gemini live quota through Gemini CLI credentials. Always normalize the
  resulting buckets to 5 Hours followed by Weekly.
  Keep per-refresh session cookies isolated to the Gemini HTTPS origin. A
  Google traffic-check redirect ends the automatic request. The import UI
  reports saving a browser session separately from verifying both live
  windows. Starting the app with `--import-gemini-cookies` opens the Google AI
  settings and invokes that same user-initiated import. An authenticated
  usage page rendered without a captured RPC can
  supply both labelled percentages and reset times when it says it just updated.
- **Forecast overlays need one coherent visual vocabulary.** The current quota
  remains the primary summary-bar layer. The elapsed-time-only pace uses the
  substantial neutral inset tick established by `PaceMarkerCapsule`; the
  forecast-at-reset median is a verdict-colored vertical tick. The confidence
  interval always stays within the bar's original full height and follows four
  explicit geometries. Ordinary intervals use an opaque solid overlay. In Used
  mode, an interval separated from the actual endpoint stays opaque and uses a
  quiet centerline connector whose ends tuck beneath both rounded caps. An
  interval that starts exactly at the actual endpoint overlaps it by one
  rounded cap radius with no dark seam; when the actual endpoint falls
  strictly inside the interval, keep the interval's rounded lower cap laid over
  the complete actual fill and draw the curved background seam only at that
  actual endpoint. When Used-mode actual, interval, and median all crowd the
  lower axis, use a translucent full-height tint with a complete rounded
  outline and emphasized far edge. In Remaining mode, forecasts stay inside
  the current remaining fill; at 8% remaining or below, preserve that fill as
  the capsule silhouette and render the confidence interval as a narrow,
  borderless inset color core. Do not expose the track through the lower
  rounded cap, use gradients or square color cuts, or make the quota bar look
  thicker. Legends
  must use the same marker shapes as the bar — never show a solid sample for a
  dashed mark, reduce the wall-clock reference to a hairline, or turn the
  forecast into a dot. Used/Remaining projection must be performed through one
  shared coordinate transform; the visible median marker must stay inside its
  confidence band, and a band clipped by the 0% or 100% boundary must remain
  saturated at that boundary instead of fading as though it ended there.
  Keep forecast semantics in the labeled status row below the Overview bar;
  detailed utilization views may carry the explicit reference legend.
- **Forecast diagnostic tiles use one stable height per density.** Long labels
  may wrap within that shared height, but no individual tile may grow and leave
  a ragged two-column grid.
- **Subscription Utilization is the forecast explainability surface.** Keep
  the legacy wall-clock pace visible alongside the forecast at reset, then expose
  recent burn, reset-history comparison, weekday/hour activity weighting,
  recent activity trend, forecast interval, safety target, evidence counts,
  coverage, and confidence. The Overview may stay concise; this detail view
  must make the explanation available without dominating the page. Keep
  "How this forecast was calculated" collapsed by default and expand it per
  quota only when the user asks.
- **Core-provider use-up ETA comes from the personal forecast.** Under each
  core quota, preserve the scannable "runs out in" conclusion, but derive it
  from `QuotaPaceForecast.runOutAt`, not the legacy elapsed-time burn rate.
  When the model does not predict exhaustion before reset, say that the quota
  is projected to last until reset instead of extrapolating a meaningless time
  beyond the refill boundary. A `Watch` ETA is explicitly possible, not certain.
- **Reset history belongs to its quota.** Render each independently resettable
  bucket's cycle history immediately under that bucket in Subscription
  Utilization. Do not restore a shared selector at the bottom of the card;
  model-scoped limits such as Spark, Fable, Gemini Web, and AntiGravity must
  remain visible at the same time.
- **Provider detail pages share one asymmetric layout.** Preserve the existing
  column ratio. The narrow left column is the quota column: quota groups and
  Subscription Utilization, nothing else. The wide right column runs cost, cost
  history, model ranking, reset history, past year, when-you-use, and service
  status last. ChatGPT, Claude, Gemini, and Grok must use the same framework.
  Overview and provider pages also share the popover shell's exact horizontal
  content inset; page-specific layouts must not add a second outer inset or
  shrink away from the scroll view's available width.

  Service status sat at the foot of the left column until 1.6.2. It was the
  shortest card on the page holding up the tallest, and moving it to the end of
  the right column is what let the two columns finish near each other — a
  deliberate change to this rule, not a drift from it. `masonryPhase` does not
  order a provider page: `PageLayoutSegments.defaultSegments` puts a non-overview
  page's modules in a single segment, so the order the descriptors are appended
  in `PageModuleCatalog.detailDescriptors` *is* the rendered order.

  Moving a default position does not move the card for everyone. `PageLayoutResolver`
  places only modules a saved config has never seen; a config that already names
  the module keeps it where it is, and a config is materialized by picking a
  width split or switching to Manual, not just by dragging. A re-homed card
  therefore needs an entry in `PageLayoutDefaultsMigration` — matched on the old
  default's exact signature, recorded once in `AppSettings.appliedLayoutMigrations`,
  and never applied to a layout that has been arranged.

  Two shapes of entry, and the choice is not free. A provider page can be
  matched *whole* — every card in both columns, no segmentation, the default
  width split — so its migration moves cards only when nothing on the page has
  been touched. The Overview cannot: its columns are planner-computed from
  measured card heights, and the layout editor keeps a hand-dragged arrangement
  in every mode, so no property of a saved Overview proves nobody arranged it.
  Do not clear an Overview's segmentation to make a new default derive; move the
  named cards out of the one named band instead, which needs no such proof.
- **Dense status history is one drawing surface, not hundreds of views.** Use
  `Canvas` (or an equivalent batched renderer) for uptime strips and avoid one
  Swift Charts instance per quota. These detail pages can display many status
  components and quota dimensions simultaneously, so per-cell view trees make
  scrolling visibly stutter.
- **`Surplus` is a robust likely-waste verdict, not a synonym for high current
  remaining quota.** Keep `Learning` while confidence is low. Only surface
  `Surplus` with at least medium confidence, a materially large median surplus
  above the safety target, and a conservative forecast bound that still clears
  that target. Risk verdicts always take precedence.
- **Bundle ID is `com.astroqore.VibeBar`.** For a release, run
  `./Scripts/next_version.py --apply` and review both values in
  `Resources/Info.plist` against [Releasing](RELEASING.md).

### 11.1 Adding a new Claude usage-limit model

Anthropic periodically adds a per-model dimension to the
`/api/oauth/usage` payload (a new `seven_day_<model>` key — this is how
Sonnet, Opus, and Fable each arrived). When you see one — in the API
response, in logs, or because AQ points it out — add it end-to-end
using this checklist. Do **not** stop at the parser; a half-added model
parses but never becomes selectable.

**2026-07 schema note.** The legacy `seven_day_<model>` keys now come
back `null`; per-model limits moved into a structured `limits` array
whose scoped entries carry the model's display name
(`{"kind": "weekly_scoped", "scope": {"model": {"display_name":
"Fable"}}}`). `ClaudeResponseParser.appendLimitsArrayBuckets` derives
the bucket id from that name (`Fable` → `weekly_fable`), so a
brand-new model **auto-surfaces in the popover with zero code
changes** — and, since the mini window's field picker merges the
runtime `QuotaFieldRegistry` (catalog-external buckets seen on this
Mac, persisted in `~/.vibebar/quota_field_registry.json`), it is
selectable in the mini window with zero code changes too. This
checklist is still required to make the model selectable in the menu
bar and to give it hand-tuned labels — but the "invisible until
someone edits the parser" failure mode is gone.

Use consistent ids for a model `<x>` (e.g. `fable`):

| Layer | Value |
|-------|-------|
| API payload key | `seven_day_<x>` |
| `QuotaBucket.id` | `weekly_<x>` |
| Mini-window group key | `claude.<x>` |
| Menu-bar field id | `claude.weekly_<x>` (built from the two above) |

**Required (correctness — without these the model is invisible):**

1. `Sources/VibeBarCore/Adapters/ClaudeResponseParser.swift` —
   add a `BucketSpec` to `knownBuckets`
   (`key: "seven_day_<x>", id: "weekly_<x>", …, groupTitle: "<X>"`) and
   the doc-comment line. Unknown payload keys are silently dropped, so
   this is the one edit that actually surfaces the data.
2. `Sources/VibeBarCore/Models/MenuBarSettings.swift` —
   add `option(.claude, "weekly_<x>", "<X> · Weekly", "<X> wk")` to
   `claudeFields` so the bucket is selectable in the menu bar / mini
   window. The `ClaudeModelBucketParityTests` suite **fails `swift test`**
   if you skip this, so it's the backstop for the required half of this
   list.

**Mini-window polish (degrades gracefully via `groupTitle` fallbacks,
but add for parity so the labels look hand-tuned):**

3. `Sources/VibeBarApp/Views/MiniWindowGroupLabelCatalog.swift` —
   add `.init(id: "claude.<x>", title: "CLAUDE · <X>", defaultLabel: "<X>")`.
4. `Sources/VibeBarCore/Models/MenuBarQuotaGrouping.swift` — two
   switches: `isBranchStyleField` (add the bucket id) and
   `quotaGroupKey` (→ `"claude.<x>"`). These decide grouping for the mini
   window, the Settings naming tree, *and* the menu bar's group merge, so
   they live in Core; `Scripts/generate_quota_naming_contract.py` scrapes
   both, so rerun it and commit `docs/contracts/quota-naming-v1.json`.
5. `Sources/VibeBarApp/Views/MiniQuotaWindowView.swift` — two switches:
   `MiniBranchCell.defaultTitle` (use `"wk"`) and `.defaultGroupTitle`
   (→ `"<X>"`).
6. `Sources/VibeBarApp/MiniQuotaWindowController.swift` —
   `miniBranchGroupKey` (→ `"claude.<x>"`), keeps AppKit panel sizing in
   sync with the SwiftUI layout.

**Nice to have:**

7. `Sources/VibeBarCore/Services/MockDataProvider.swift` — add a sample
   `weekly_<x>` bucket to the `.claude` branch so mock mode is
   representative.
8. `Tests/VibeBarCoreTests/ClaudeParserTests.swift` — extend
   `testEachModelGetsItsOwnGroup` (present) and
   `testWebUsageBucketsIncludeDesignWhenPresent` (null) fixtures.

**Already automatic — do not add per-model code here:** the main popover
(`PopoverRoot`), the status item, `OverallFillRate`,
`SubscriptionUtilizationView`, and the Misc page all group Claude
buckets by `QuotaBucket.groupTitle`, so a new model appears there the
moment step 1 lands.

### Writing a file two clients share

`settings.json` has two writers (this app and Vibe Bar Desktop, in any
combination of versions). The full rule is
`docs/contracts/settings-write-v1.md`; three traps are worth naming here
because each one passed its first round of tests.

- **A merge measured against the file cannot tell a user's choice from a
  materialised default.** The load-time write fills in every key the
  file did not carry, so the first save looks like the user just changed
  all forty settings, and the next external edit reports most of the
  document as lost. What this process changed is what changed *here*:
  diff against its own previous value.
- **Atomic writes replace the inode**, so a `DispatchSource` on the file
  descriptor goes quiet after the first replacement — and it is the
  second write, not the first, that proves a watcher works. A missing
  file has the mirror problem: the write that creates it happens before
  there is anything to watch, so a successful re-open after a failed one
  *is* the change.
- **Quota amount consent is local.** `deviceSync.quotaAmountsConsent`
  defaults to `unasked` and uses the enclosing `deviceSync` merge unit.
  An older writer can drop the key, which withdraws consent. The macOS model
  flushes explicit consent changes via SettingsStore. The engine reads the
  persisted choice before transport and journals withdrawal in its sync store.
- **A key another writer has never heard of is not a choice it made.** A
  file that comes back without `displayItems` keeps the switches last seen
  (`SettingsStore.readTheirs`); reading its absence as "everything on" would
  undo the person's switches whenever an older client rewrote the file.
- **Testing the merge function is not testing the merge.** Replacing the
  store's merged write with a whole-file one left every test of the pure
  helper green. If a change claims the file survives a save, a test has
  to drive the thing that saves.

## 12. Releases

- Follow [RELEASING.md](RELEASING.md) for the complete tag, asset, signing,
  notarization, and draft-publishing flow.
- Bundle ID is `com.astroqore.VibeBar`. Preview with
  `./Scripts/next_version.py`, then use `--apply` for the release PR.
  App CalVer `YY.MMDD.R` uses Asia/Shanghai (UTC+8), a four-digit month
  and day, and a serial starting at 1 daily across published Main and Dev
  releases only. Builds and drafts consume no serial. Shared libraries
  keep SemVer. Sparkle orders updates by increasing integer
  `CFBundleVersion` (129 after 128). Check the tag before publishing with
  `./Scripts/release_app.sh --check-only --channel dev v26.1226.1-dev.129`
  using the actual channel and tag.
- Confirm `Resources/VibeBar.entitlements` still matches the rule in
  **§ 4.5** — empty `<dict/>`, no `app-sandbox` key.
- Run **§ 4.3 – § 4.6** before tagging or announcing a release. The GitHub
  workflow repeats those checks on a macOS 26 runner.
- Main tags are exactly `v` plus `CFBundleShortVersionString`. Dev tags are
  `v<CFBundleShortVersionString>-dev.<CFBundleVersion>`. The workflow creates
  a draft GitHub Release so its assets can be inspected before publishing.
- Every published release must include the ZIP, checksum, and signed
  `appcast.xml`. The workflow requires the repository Actions secret
  `SPARKLE_ED_PRIVATE_KEY`, exposes it only to the release-asset build step,
  and passes it to Sparkle over standard input. The matching public key is
  `SUPublicEDKey` in `Resources/Info.plist`.
- Main is Sparkle's default channel; Dev adds the `dev` channel and still
  receives Main releases. Published release appcasts are promoted by
  `publish-update-feed.yml`, which regenerates against the latest feed before
  writing the machine-managed `updates` branch at
  `https://raw.githubusercontent.com/AstroQore/vibe-bar/updates/appcast.xml`.
  Never hand-edit that shared appcast.
- The license is AGPL-3.0-only, with `Sources/VibeBarSyncKit/` under
  Apache-2.0; don't relicense either without an explicit board decision.
- Releases remain ad-hoc signed when Apple credentials are absent. With the
  documented Developer ID secrets, the same workflow signs with hardened
  runtime, notarizes, and staples the unsandboxed app. There is no Homebrew
  formula in this repo.

## 13. What You Should Not Change Without Explicit Instruction

- The license. AGPL-3.0-only, and Apache-2.0 for `Sources/VibeBarSyncKit/`,
  are board decisions, not a code style choice.
- The bundle ID `com.astroqore.VibeBar`.
- The sandbox state in `Resources/VibeBar.entitlements`. The plist is
  intentionally empty (see § 6) so the misc-providers feature can read
  browser cookies and probe AntiGravity. Don't re-add
  `app-sandbox` without first coordinating those features.
- The persistence root `~/.vibebar/`. New persistent state goes through
  `VibeBarLocalStore`.

## 14. When In Doubt

- For build / package / install only, [AGENT-DEPLOY.md](AGENT-DEPLOY.md)
  is the focused walkthrough.
- For PR-only work, [AGENT-PR.md](AGENT-PR.md) is the focused
  walkthrough.
- For human-facing rules, [CONTRIBUTING.md](CONTRIBUTING.md) wins on any
  conflict — update this file if it has drifted.
- For end-user product information, [README.md](README.md),
  [README.ja.md](README.ja.md), [README.zh-TW.md](README.zh-TW.md) and
  [README.zh-CN.md](README.zh-CN.md).
