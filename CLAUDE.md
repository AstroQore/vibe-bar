# CLAUDE.md

Auto-loaded by Claude Code at the start of every session in this
repository. The full operating manual for AI agents — including the
canonical project layout, build/test/package/install flow,
home-directory rule, PR workflow, and release checklist — is in
[AGENTS.md](AGENTS.md). Read it whenever you are about to:

- Touch any code, resource, or script in this repo.
- Build, sign, or smoke-test the `.app` bundle.
- Open a pull request against `AstroQore/vibe-bar`.
- Cut a release.
- Investigate a "the app launches but everything is empty" report
  (usually a leftover sandbox container — see `AGENTS.md` § 6).

`AGENTS.md` is self-contained and authoritative. The companion docs
([AGENT-DEPLOY.md](AGENT-DEPLOY.md), [AGENT-PR.md](AGENT-PR.md),
[CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md),
[README.md](README.md), [README.ja.md](README.ja.md),
[README.zh-TW.md](README.zh-TW.md), [README.zh-CN.md](README.zh-CN.md)) are focused
or human-facing subsets — `AGENTS.md` is the version Claude should
default to.

## Project at a glance

- **What it is.** A native macOS menu-bar app for Codex and Claude Code
  users. Pure Swift package, ad-hoc-signed and **unsandboxed**,
  distributed as source. No Xcode workspace, no installer, no
  notarized release, no production server.
- **Targets.** `VibeBarApp` (AppKit/SwiftUI executable) and
  `VibeBarCore` (pure-Swift testable library). Heavy logic lives in
  Core; UI glue in App.
- **Build output.** `.build/Vibe Bar.app` (literal space in the name).
  Optional install location: `/Applications/Vibe Bar.app`.
- **License.** AGPL-3.0-only; the sync kernel `Sources/VibeBarSyncKit/` is
  Apache-2.0 (its own `LICENSE`). Bundle ID `com.astroqore.VibeBar`.
- **Persistence.** Real user home: `~/.vibebar/`. The optional
  `usage_authority_prices.json` holds up to five resolved price tables for
  takeover comparisons and may have one `.bad` diagnostic copy. Keychain holds Claude
  session cookies and the resolved Claude organization ID.
- **Toolchain.** macOS 26 (Tahoe) or newer, Xcode 26 / Swift 6.2.

## Critical rules for Claude

The Mac app uses CalVer `YY.MMDD.R` (Asia/Shanghai, UTC+8). Main and Dev
share a daily counter starting at 1. Only published releases count.
For example, `v26.1226.1-dev.129` can be followed by `v26.1226.2`.
Sparkle compares the increasing integer build number. Shared libraries
keep SemVer. See [Releasing](RELEASING.md) for the release checklist.

These rules cause silent failures or public-repo accidents if
ignored. The full reasoning and grep recipes live in `AGENTS.md`.

0. **UI fluency is a requirement.** Any change to an interactive
   surface (popover, Workbench, Settings, mini windows) must keep it
   smooth: no heavy work in SwiftUI `body` or binding getters, cache
   per-data-change derivations, downsample charts, scope `TimelineView`
   timers, and never let hot paths write `AppSettings` per tick. A
   visible hitch is a blocker, not a follow-up. See `AGENTS.md` § 7,
   first bullet.

1. **Real-home routing.** Any path under the user's real home
   (`~/.codex/`, `~/.claude/`, `~/.config/claude/`, `~/.vibebar/`,
   `~/.gemini/`) must resolve through `RealHomeDirectory`
   (`VibeBarCore`'s shadow of agent-session-kit's helper — it adds the
   demo-mode override, see `AGENTS.md` § 6.5). The
   sandbox is gone, so the rewrite trap is gone too — but keeping
   every call site routed through one helper means re-enabling the
   sandbox later (or auditing on a sandboxed fork) doesn't require
   touching every credential read again. New hits in product code on
   `NSHomeDirectory()`, `FileManager.default.homeDirectoryForCurrentUser`,
   `NSHomeDirectoryForUser`, `URL.homeDirectory`, or `getenv("HOME")`
   are still bugs. The standalone `VibeBarHook` uses `getpwuid(getuid())`
   to avoid linking Core or trusting the caller's HOME. See `AGENTS.md` § 6.
2. **No secrets or personal paths in source.** No real OAuth tokens,
   real session cookies, real organization UUIDs, real account IDs,
   real email addresses, `/Users/<name>` paths, or machine hostnames in
   source, tests, fixtures, or log strings. Use `/Users/example/...`
   and synthetic JWTs. Route credential or email logging through
   `SafeLog.sanitize` / `EmailMasker`.
3. **Don't re-add the app sandbox.** Vibe Bar runs unsandboxed on
   purpose so the misc-providers feature can read browser cookies and
   probe AntiGravity (see `AGENTS.md` § 6). If something needs the
   sandbox back, that is a feature-level coordination, not a
   one-line entitlement edit. The flip side: unsandboxed *is not* a
   license for casual filesystem access — read only the credential /
   cookie / config files you actually need. Alongside "Chrome Safe Storage"
   for browser cookies, the explicit Cursor account-events probe can read
   "Cursor Safe Storage" only when SpaceXSI and agent refresh tools
   are enabled, Cost Privacy Mode is off, and Cursor's database holds
   a recognized encrypted token. The app reads the file and Keychain
   item. macOS updates the item's access control if the person chooses
   Always Allow. The password and decrypted token stay in memory.
   Never write outside
   `~/.vibebar/`, never log raw secrets. There are exactly seven
   documented exceptions: whole-session removal — to the Trash through
   `SessionTrasher`, or for good through `SessionDeleter` only when the
   Trash is unavailable and the user then chooses it — performed only at
   the user's explicit request and on the containment / symlink /
   re-parsed-session-id terms `AGENTS.md` § 5 sets out; session
   conversion, which only creates a new Claude Code or Codex session
   file through `SessionConverter`, strictly below that harness's
   existing session root, with a new id, never through a symlink, and
   never replacing an existing file (`RENAME_EXCL`); the Skills manager, which may write to
   `~/.agents/skills/` and the seven managed app skills directories
   and nowhere else, only through `SkillSyncEngine` / `SkillsService`;
   the Agent Library, which may write the MCP configuration files,
   global instruction files, subagent and slash-command folders and
   hook files `AGENTS.md` § 7 lists and nowhere else, only through
   `AgentLibraryService` (allowlisted by `AgentLibraryFiles`), re-reading
   revisions, preserving unrelated configuration, backing up under
   `~/.vibebar/agent_library/` first, never through a link, and changing
   or removing only what its ownership receipts say it wrote — a hook
   through `applyHookPlan` after confirmation. For Grok Build desktop,
   confirm installation or reuse of the local `VibeBarHook --cursor-hook`
   command in `~/.cursor/hooks.json`. Consent covers automatic relocation
   and withdrawal through the same plan checks when the event and entry
   fingerprint uniquely match. Keep duplicate entries and their receipt.
   Leave `~/.grok/config.toml` alone;
   the E-ink displays feature, one of the three paths that write *off*
   this Mac — `EInkSyncService` through `DotDeviceClient` and nothing
   else reaches a panel, the API key stays in the vault behind
   `EInkCredentialStore`, and the only new file is
   `~/.vibebar/eink_state.json`; the optional model layer, another
   path off this Mac — `ModelGateway` through
   `URLSessionModelTransport` and nothing else sends to a model
   endpoint, only to the base URL the user configured (`https`, or
   `http` to loopback only), off by default and gated per data class,
   keys in the vault behind `ModelEndpointCredentialStore`, no request
   or response body on disk or in a log, and the only new files are
   `~/.vibebar/model_usage.json` and its applications'
   `~/.vibebar/session_insights.json` (counts and verdicts, no content);
   and the memory engine, which writes
   into the one Obsidian vault the user bound and nowhere else, only
   through `MemoryVaultFiles` (new notes under `notes/` or
   `<domain>/notes/`, a new hub under `hubs/` or `<domain>/hubs/`, the
   lead paragraph of an existing hub there (previous lead kept under its
   `## History`), named front-matter keys of a note a tool call
   named, a hub's marked block, `_system/BRIEF.md` and `<domain>/_BRIEF.md`,
   `_system/memory.json`, and `_system/views/*.base` on initialise),
   inside the resolved vault root, never through a symlink or into a
   dot-folder, never deleting or moving a note; its cache lives in
   `~/.vibebar/memory/`. See `AGENTS.md` § 7 for the full terms of
   all seven. The third path off this Mac writes no new file, so it is
   not one of the seven: creating a group on the Vibe Bar relay talks to
   its control plane only through `ControlPlaneClient` (plus
   `RelayRegionLatency`'s `GET /health` to each listed relay), only after
   the person chose that path and pressed Sign In, with the platform token
   (and beside it an unfinished creation's request id) in the vault behind
   `ControlPlaneCredentialStore` and only
   `deviceSync.controlPlane` added to `settings.json`
   (`AGENTS.md` § 7). The exit region guard also writes no file: only
   `ExitRegionGuard` asks a provider's own host for its country, without a
   credential, before an account request, and never keeps the exit IP; a new
   path that contacts a provider with an account must ask it first
   (`AGENTS.md` § 7). Separately, an OAuth refresh may write the renewed tokens
   back to the CLI's own credential file
   (`~/.codex/auth.json`, `~/.grok/auth.json`) — only through
   `CodexCredentialReader.saveOAuth` / `GrokCredentialsStore.writeRefreshed`
   (`AGENTS.md` § 7).
4. **Verification before completion.** Before claiming a change works,
   run all four:

   ```sh
   swift build
   swift test
   ./Scripts/build_app.sh release
   codesign -d --entitlements - ".build/Vibe Bar.app"
   ```

   The `codesign -d` output should be an empty `<dict/>` plist (no
   `app-sandbox` key). Then `open ".build/Vibe Bar.app"` and confirm
   `ls ~/Library/Containers/com.astroqore.VibeBar/Data/ 2>&1`
   reports "No such file or directory" — the sandbox container should
   not exist. If a leftover container from an older build is still
   there, `rm -rf ~/Library/Containers/com.astroqore.VibeBar/`.
5. **Use AQ's GitHub privacy email identity.** This repo's local git
   config is already set; do not overwrite it with a personal mailbox.
   Match the existing log style: imperative subject ≤ 70 chars, no
   `feat:`/`fix:`/`chore:` prefixes, optional `Co-Authored-By:`
   trailer. Put conventional prefixes such as `feat/`, `fix/`, or
   `docs/` on branch names, not commit subjects. Never force-push
   `main`.

6. **Branch first, PR always.** Start from current `main`, create a
   topic branch, and submit changes through a PR against `main`. Do not
   push directly to `main` unless AQ explicitly asks for an emergency
   direct push. Because multiple local agents may work here at once,
   prefer a separate Git worktree for non-trivial changes; if the user
   did not mention worktrees, decide and proceed instead of stopping to
   ask.

## Heavy lifting

For maintenance flows that AQ owns on his Mac (sync → branch/worktree →
change → build → test → sign → smoke-test → optional install → commit →
push branch → open PR against `AstroQore/vibe-bar`), there is a
dedicated maintainer skill `vibe-bar-maintainer`. Invoke it whenever
the work is "AQ asked me to maintain Vibe Bar." For one-off contributor
work (e.g. a guest agent opening a PR), `AGENTS.md` plus this file are
sufficient.
