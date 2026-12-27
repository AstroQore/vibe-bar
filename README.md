<p align="center">
  <img src="Resources/AppIcon.png" alt="Vibe Bar" width="128">
</p>

<h1 align="center">Vibe Bar</h1>

<p align="center">
  <strong>Track coding subscriptions and agent activity from the macOS menu bar.</strong><br>
  <sub>See what’s left before reset, then trace usage back to a model, project or session.</sub>
</p>

<p align="center">
  <a href="https://github.com/AstroQore/vibe-bar/actions/workflows/ci.yml"><img src="https://github.com/AstroQore/vibe-bar/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/AstroQore/vibe-bar/releases/latest"><img src="https://img.shields.io/github/v/release/AstroQore/vibe-bar?display_name=tag" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-000000?logo=apple" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white" alt="Swift 6.2">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0--only-blue" alt="AGPL-3.0-only"></a>
</p>

<p align="center">
  <a href="https://github.com/AstroQore/vibe-bar/releases/latest">Download</a> · <a href="#start">Quick start</a> · <a href="#tools">Supported tools</a> · <a href="#mcp">MCP</a> · <a href="#privacy">Privacy</a> · <a href="#build">Build</a><br>
  <strong>English</strong> · <a href="README.ja.md">日本語</a> · <a href="README.zh-TW.md">繁體中文</a> · <a href="README.zh-CN.md">简体中文</a>
</p>

For Windows and Linux, see [Vibe Bar Desktop](https://github.com/AstroQore/vibe-bar-desktop). Features and releases vary by client.

![Overview with provider quotas, forecasts, cost and service status](docs/screenshots/popover-overview-light.png)

<a id="start"></a>

## Quick start

1. On an Apple silicon Mac running macOS 26 or later, download the [release ZIP](https://github.com/AstroQore/vibe-bar/releases/latest). Unzip it, move **Vibe Bar.app** to Applications and launch it.
2. Click the menu bar icon. Open Settings and connect one provider. Depending on the service, use an existing CLI login, sign in to the web console or provide an API key. See [browser permissions](docs/browser-data-permissions.md) if import fails.
3. Check the reset time on Overview. Run a request in your coding tool, then open **Workbench → Usage Stats** to see which model handled it. A subscription can report quota even when the tool has no local request history.

If Gatekeeper blocks an ad-hoc build, verify the ZIP against its release checksum and confirm the source before approving it in **System Settings → Privacy & Security**.

This guide follows the main branch. Some features may reach stable releases later.

**Updates.** Choose Main for stable releases or Dev for previews in **Settings → System**. Dev also receives Main releases. Use **Check for Updates** to check manually.

## Will the plan last until reset?

Open a provider card to compare short and weekly windows. The forecast learns from completed cycles and your activity by weekday and hour. While it says **Learning**, use the provider’s current balance and reset time. Once there is enough history, **Watch** or **At risk** flags a window worth checking before a long run.

Enable **Quota Alerts** for local notifications. Credit balances and extra usage appear separately from the percentage that resets. Check service status when a request fails despite available quota.

![OpenAI quota windows and usage history](docs/screenshots/popover-openai-light.png)

Customize the [menu bar](docs/menu-bar-studio.md) for a single number or keep a floating Mini Window visible. Choose **Custom → Open Studio** in Mini Windows settings to [arrange gauges and text](docs/mini-canvas.md) on a grid or freely. [Dot. Quote/0 groups](docs/eink-screen-groups.md) can show selected metrics on e-ink displays.

![Compact Mini Window](docs/screenshots/mini-compact-light.png)

## Where did the tokens go?

**Usage Stats** groups requests by the tool that ran them. Claude Code and Cowork can draw on the same subscription while keeping separate usage records. Filter the request list and export the selection as CSV. API-equivalent cost estimates help compare models. Your provider’s invoice determines what you pay.

![30-day usage totals, tools and quota windows](docs/screenshots/workbench-usage-light.png)

**Sessions** searches local conversations. Inspect tool calls, export Markdown or convert a supported session into a new Codex or Claude Code session. The original transcript stays intact during conversion.

![Search results and transcript](docs/screenshots/workbench-sessions-light.png)

**[Library](docs/agent-library.md)** shows which agents use each skill, MCP server or instruction file. Check ownership before changing a shared resource. For optional session classification and project suggestions, configure an endpoint and permitted data in **Settings → Models**.

## Using more than one machine

- **Macs** — Pair devices in a workspace to share encrypted usage, quota snapshots and recent session metadata. Transcript sharing is optional. Requests without a native usage ID count once per reporting device. See [collections](docs/device-sync-collections.md) and [library sync](docs/device-sync-library.md).
- **Setting up the first Mac** — Choose **Use the Vibe Bar relay**, sign in with GitHub, and Vibe Bar picks the nearest region and creates the group. Every later device joins with a pairing code and no account. **Use my own relay** keeps the self-hosted path. See [the Vibe Bar relay](docs/device-sync-official-relay.md). *Preview:* the hosted service behind **Use the Vibe Bar relay** is in early access and creates groups only for admitted accounts; any other account is told it is not open yet and can choose **Use my own relay**. The iPhone app has not been released yet.
- **Linux servers** — Install [VibeBar Probe](https://github.com/AstroQore/vibebar-probe) on a systemd host. A probe release with the `join` command joins a device sync group with a pairing code as a write-only device: it sends its own usage and reads nothing. *Preview:* no probe release has that command yet. Older probes forward encrypted usage through the previous remote feature; select **Include in totals** for each of those machines. [Setup guide](https://vibebar.aqor.io/docs/guide/remote-probes)

![Two offline devices and their inclusion settings](docs/screenshots/popover-machines-light.png)

<a id="mcp"></a>

## Connect an agent

Enable MCP in Settings and keep Vibe Bar running. For Claude Code, run the following command. Other clients can use the [setup guide](docs/agent-setup/prompt.md).

```sh
claude mcp add --scope user vibebar -- "/Applications/Vibe Bar.app/Contents/MacOS/VibeBar" --mcp-stdio
```

Try asking “Which model used the most tokens this week?” The stdio bridge connects to a local Unix socket. Only connect trusted clients, as session searches can return private text. Quota refresh, skill installation and memory writes have separate controls.

To share context across agents, bind an Obsidian vault in **Workbench → Memory**. Start with `memory.context`, search with `memory.search` and open a note with `memory.read`. Enable memory writes only if agents should update the vault. [Memory guide](docs/memory-engine.md)

<a id="tools"></a>

## What Vibe Bar reads

| Surface | Quota and status | Cost and activity |
| --- | --- | --- |
| ChatGPT Agentic (Codex) | Codex subscription windows, Spark, credits and reset credits, plus OpenAI status | `~/.codex/sessions/**/*.jsonl` |
| Claude Code / Cowork | 5 Hours, Weekly, per-model weekly, Anthropic status | `~/.claude/projects/**/*.jsonl`, Claude.app's Cowork transcripts |
| Gemini + AntiGravity | Gemini Web quotas, local AntiGravity language-server quotas | Local Gemini / AntiGravity usage records |
| Grok + Grok Build | Grok quota, Grok Build Models and Other Models, Grok Bot weekly, SpaceXSI + Grok Build status | Local Grok records, Cursor account usage events; Cursor sessions from `~/.cursor/chats` and the agent transcripts under `~/.cursor/projects/*/agent-transcripts`; Grok Bot sessions are read-only |
| Devin | Cognition's Daily and Weekly windows from the `devin` CLI's plan cache; Devin status | `~/.local/share/devin/cli/sessions.db` (CLI and Devin app), costed by model |
| Mistral Vibe | Mistral AI's Monthly window from a console.mistral.ai browser session; Mistral status | `~/.vibe/logs/session/*/meta.json`, costed at Mistral's API rates; Vibe 3.1's unified store (`~/.vibe/logs/session/unified/`) as read-only sessions |
| Muse Code | Meta AI's 5 Hours and Weekly windows, read with the `muse` CLI's login once macOS allows it; Meta Model API status | `~/.local/share/muse/sessions/**/session.jsonl` — tokens, costed at Meta's API rates (a subscription has no per-token bill) |
| Muse | Meta AI's Weekly window and plan from a muse.ai browser session, through the web app's own subscription request (its per-deployment id is found in muse.ai's public scripts and cached); no public status page | Muse.app's cached main chat (`~/Library/Caches/ConversationCache/hatch-*.json`) as read-only sessions — no model or token counts, so no cost |
| DeepSeek Harness, OpenCode, WorkBuddy, CodeBuddy Code | No quota tracked | Local reply tokens and estimated costs when prices are available. WorkBuddy and CodeBuddy usage support is provisional. |
| Misc providers | Each provider's own coding- or token-plan endpoint | Quota-only unless an adapter exposes local usage |

Overview and provider pages show Codex credit balances separately from limit
resets. Claude can report promotional Cloud and Duet credits, including the
24-hour limit within Duet's weekly allowance, and monthly extra usage. With
Claude Web, Vibe Bar also reads the same organization's USD balance from
`/prepaid/credits`: an empty balance shows as 0, and when it cannot be read the
last balance stays with its age and the reason. Privacy mode hides these figures.

Provider contracts change without notice. Vibe Bar keeps refresh errors
visible, keeps the last known good snapshot, and never presents stale data as
a successful update.

## More coding plans

The Misc page keeps provider-specific quota semantics simple and scannable.
Supported integrations include Copilot, OpenCode Go, Ollama Cloud, OpenRouter, DeepSeek,
Kilo, Kiro, Zhipu GLM, Xiaomi MiMo, Kimi, MiniMax, iFlytek Spark, Alibaba
Bailian, Volcengine Coding and Agent Plans, Tencent Hunyuan, Baidu Qianfan and
Warp. Sign in through the app's own WebView, import a browser cookie, or paste
a key — whatever the provider's console offers.

In **Settings → Misc Providers**, enable the plans you want to see.

- **OpenCode Go** — In the subscribed workspace, open [Console](https://opencode.ai/console) → API → API keys. A personal key with Models Read and Usage Read is sufficient. The default card also accepts `OPENCODE_API_KEY`. A rejected key and an inactive subscription are reported separately.
- **Vercel Token Pass** — Create an [AI Gateway key](https://vercel.com/~/ai-gateway/api-keys) for the subscribed team. A Token Pass-only key works. Vibe Bar sends it only to the [credits endpoint](https://vercel.com/docs/ai-gateway/sdks-and-apis/rest-api) and shows the monthly grant and the five-hour window when present. Plus has no five-hour cap. The ordinary Gateway balance is separate.
- **Xiaomi MiMo** — Sign in on the [Token Plan page](https://mimo.mi.com/platform/console/plan-manage) and import the current session. Cookies for the previous domain cannot authenticate this console.
- **Ollama** — Sign in at [Usage](https://ollama.com/settings). When a weekly limit blocks the session, the card displays the provider’s resumption time.

![Ollama, Zhipu GLM, Kimi and MiniMax plan windows](docs/screenshots/popover-misc-light.png)

## About the screenshots

These screenshots were captured on December 20, 2026 in **demo mode** using
the release build and a separate home directory generated by
[`Scripts/demo_home.py`](Scripts/demo_home.py). The quota, forecast, cost and
ledger numbers are one maintainer's real usage, copied; everything that would
identify a person — account ids, machine names, paths, sessions, cookies,
Keychain items — is replaced or fabricated, and every refresh that would
leave that directory is switched off. The agent sessions and skills are
written for the occasion. [`Scripts/capture_demo_screenshots.sh`](Scripts/capture_demo_screenshots.sh)
opens each surface in both appearances and captures it over a flat backdrop;
`DemoMode.swift` is the switch.

<a id="privacy"></a>

## Privacy and local data

Vibe Bar has no telemetry pipeline and no hosted plaintext analytics backend.
Local and remote-Probe usage analysis stays on this Mac. The optional hosted
account/control service stores workspace, enrollment, Relay directory and
audit metadata only. Derived state stays under:

```text
~/.vibebar/
├── settings.json
├── quotas/
├── cost_snapshots/
├── scan_cache/
├── scan-cache-*.seen
├── pricing_sources/
├── pricing_cache.json
├── quota_limits.json
├── service_status.json
├── usage_events.sqlite3
├── session_index.sqlite3
├── remote_core.json
├── remote_usage.sqlite3
├── sync/               (device sync)
├── cost_history.json
├── eink_state.json
├── memory/             (index, usage counts and state per bound vault)
├── model_usage.json
├── session_insights.json
├── quota_alert_state.json
└── mcp.sock            (only while the app runs, mode 0600)
```

- Refreshing OAuth can update Codex and Grok credential files. Scanning leaves transcripts intact. Explicit conversion creates a new session. Removal uses the Trash where available and asks before permanent deletion. Exports go to the location you choose.
- The Skills manager writes to `~/.agents/skills/`, six managed harness skill
  roots, and the narrow native skill fields in Codex/Claude/Gemini/Grok/Muse
  Code/Mistral Vibe user config. Every config patch is backed up under `~/.vibebar/skill_backups/`.
- **Grok Build desktop usage** starts when you approve the Cursor `stop`
  command in Settings → SpaceXSI. Vibe Bar records completed turns locally
  in a queue drained after ledger commit, including token counts, model, turn and session IDs,
  timing and status. It discards message text and workspace paths. Unknown
  models count toward tokens only. Turning off the hook or SpaceXSI drains
  verified turns and removes the uniquely matching entry from `~/.cursor/hooks.json`.
  Duplicate matches stay in place for review. CLI collection continues
  through `usage.json`. Cursor IDE and CLI also run the command. Their
  events are ignored. User hooks make Grok Build request trust in more
  folders. Unverified stops are retried for up to seven days. Settings
  reports truncation when the inbox fills. Privacy mode stops capture
  and clears the inbox. Earlier desktop turns are not backfilled.
- The Library writes only the selected MCP entries in its supported native
  config files, selected global instruction files or owned links, and
  subagent or slash-command files in the agents' own folders that it created or
  you adopted (never a file you changed), hook entries it wrote after you
  confirmed the exact command, and its own marked blocks in instruction
  files. It
  preserves unrelated fields and stores private, owner-only backups under
  `~/.vibebar/agent_library/`. Inventory is read-only and does not start MCP
  servers; linked skill source trees remain under their existing owner.
- Shared memory reads only the Obsidian vault you bind (and Obsidian's vault
  list, to offer it). It writes into that vault only: new notes under
  `notes/`, front-matter fields of a note a tool call named, the marked block
  of a hub, `_system/BRIEF.md` and each segregated domain's `_BRIEF.md`,
  `_system/memory.json`, and the views when you initialise an empty vault —
  never `.obsidian/` or any other dot-folder, never through a symbolic link,
  and agents' writes only while you allow them. Note text is never logged.
- Vibe Bar-owned cookies and provider secrets live inside one versioned
  Keychain Vault, not one prompt-generating item per secret.
- E-ink publishing sends the figures you select after you add a key and enable it. The panel has no
  local API, so each rendered slide is posted to `dot.mindreset.tech` with
  your Dot. API key and drawn onto the device there. The key lives in the
  Keychain Vault; `eink_state.json` holds a hash of what was last drawn and
  the panel's last reported status.
- Models (Settings › Models) is off by default and sends nothing until you
  switch it on, add an endpoint, choose it for a use and allow a kind of data
  (metadata only, memory notes, session excerpts — each off until you turn it
  on). Then a request carries only the text a feature put in it, goes only to
  the base URL you entered (`https`, or plain `http` to this Mac's loopback),
  never follows a redirect, sends no cookie, and carries that endpoint's key
  from the Keychain Vault. Privacy Mode and demo mode stop every request. No
  request or response body is written to disk or to the log;
  `model_usage.json` holds only today's request and token counts and the last
  error's category. **Test Connection** sends one fixed sentence. The
  session intelligence features each have their own switch (off by default)
  and a daily request cap, and send only: the end of an agent's last message
  (at most 600 characters, secrets and email addresses masked) for session
  status — *session excerpts*; titles, project folder names, branch names and
  action counts for work categories, skill names and descriptions for skill
  diagnostics, and a session's title and the paths it used (home written as
  `~`) for project suggestions — *metadata only*; and memory note text for
  the memory engine — *memory notes*. `session_insights.json` keeps counts,
  verdicts and your accepted or ignored suggestions, never what was sent.
- Device sync is off by default. Joining a workspace sends end-to-end
  encrypted presence, usage, quota snapshots and recent session metadata to
  its Relay. Quota records identify accounts by a workspace-keyed hash.
  An excluded directory hides the project field in usage records and
  withholds the entire session from session sync. Transcript sharing and
  pre-push are separate opt-ins. Balances, grants, spend, reset credits and
  money-based quotas are a further opt-in inside quota sync, off until you
  agree; turning it off publishes a record without them at once, also while
  sync is paused. Shared excerpts contain redacted text and
  brief tool previews and expire after 90 days. Provider credentials,
  recovery keys and raw logs stay local. Separate opt-ins allow eligible skills,
  shared global instruction sections and allowlisted display preferences.
  A new skill requires confirmation before installation. The Relay sees transport metadata
  and authenticates the device with its workspace bearer. Usage detail is
  retained for up to 400 days. Requests without a native usage ID count on
  each reporting device. Privacy Mode and demo mode pause device sync. If the
  relay's operator pauses the group, everything stays on your devices and
  syncing continues by itself once it is resumed.
- Creating the first group on the Vibe Bar relay is opt-in: nothing is sent
  to the control plane (`vibebar.aqor.io`, or one you enter under
  **Use a different control center**) until you choose that path and press
  **Sign In with GitHub**. Then the GitHub sign-in runs in a system web sheet
  and the control plane hands this Mac its own sign-in token — Vibe Bar never
  sees your GitHub token — kept in the Keychain Vault. Creating the group
  sends that token, this Mac's two public keys, the region you chose and a
  random request id. No usage, private key or recovery key goes to the
  control plane; your devices then talk to the relay with end-to-end
  encryption as above. Choosing a region times three `/health` requests to
  each offered relay. **Sign Out** revokes the token and deletes it; in
  Privacy Mode it only deletes it, without contacting the control plane.
- The other things Vibe Bar sends out are narrow and each is yours to start:
  a Skills search sends your query to `skills.sh`; Check Updates (or the
  opt-in, off-by-default daily check) asks `api.github.com` and `github.com`
  which commit each installed skill's repository is at and downloads only the
  archives that moved, sending the repository name and branch and nothing
  else; enrolling a remote machine
  posts its name and public keys; remote sync posts acknowledgement cursors to
  the Relay, which cannot read the payloads it carries. Provider refreshes
  send your own credentials to the providers you configured, and nothing else.
- Quota alerts are optional system notifications, off until you turn them
  on; they are posted by macOS on this Mac and go nowhere else. They name the
  provider, the window and the numbers — never an email, an account id or a
  token — and leave dollar amounts out in Privacy Mode.
  `quota_alert_state.json` records which alerts were already sent.
- If you list allowed exit regions for a provider, Vibe Bar first asks that
  provider's own site which country it sees, with no credential in the request,
  and refreshes only if the country is on your list. It keeps the country in
  memory and never the IP address. Providers that offer no such answer, Google
  among them, cannot be verified and refresh as usual. Off by default.
- Privacy Mode clears derived cost data and keeps cost history off disk while
  enabled. Retention is configurable, and Cost Data can be cleared manually.

Vibe Bar runs without the App Sandbox for browser import and local AntiGravity discovery. See [the project guide](AGENTS.md) for file access details.

<a id="cost-data-recovery"></a>

### Recover local cost data

The `scan-cache-*.seen` markers beside `scan_cache/` record which tools
have had a scan cache. If the directory is deleted while those markers
remain, Vibe Bar enters lossy recovery and pauses historical cost corrections
for the affected tools. Gemini CLI also pauses usage updates if its record
of which sessions the chat logs covered is lost.

Quit Vibe Bar before backing up or restoring `scan_cache/` and the matching
markers together. To start over, choose **Settings → Cost Data → Clear cost
data**, then **Rescan cost logs**. This erases derived local cost history.
Only usage still present in the source logs can be rebuilt.

<a id="build"></a>

## Build from source

VibeBarApp hosts the native interface. VibeBarCore handles accounting and storage. [agent-session-kit](https://github.com/AstroQore/agent-session-kit) supplies session parsing and local MCP transport. Check **Settings → System → Components** for the version compiled into your build.

Requirements: macOS 26+, Xcode 26, Swift 6.2+.

```bash
git clone https://github.com/AstroQore/vibe-bar.git
cd vibe-bar
swift test
./Scripts/build_app.sh release
open ".build/Vibe Bar.app"
```

The package contains the `VibeBar` executable and the testable `VibeBarCore`
library. The packaging script assembles `.build/Vibe Bar.app`, copies its
resources and the Sparkle framework, and ad-hoc signs the bundle.

## Contributing

The Mac app uses CalVer `YY.MMDD.R` (Asia/Shanghai, UTC+8). Main and Dev
share a daily counter starting at 1. Only published releases count.
For example, `v26.1226.1-dev.129` can be followed by `v26.1226.2`.
Sparkle compares the increasing integer build number. Shared libraries
keep SemVer. See [Releasing](RELEASING.md) for the release checklist.

- [CONTRIBUTING.md](CONTRIBUTING.md) — concise human contributor guide.
- [AGENTS.md](AGENTS.md) — complete repository rules for coding agents.
- [AGENT-PR.md](AGENT-PR.md) — branch, verify, push, and open a PR.
- [AGENT-DEPLOY.md](AGENT-DEPLOY.md) — build, package, verify, and optionally
  install on a Mac.
- [SECURITY.md](SECURITY.md) — report vulnerabilities without exposing secrets.

Provider APIs and quota contracts move quickly; focused adapters, fixtures
and UI refinements are welcome.

## Acknowledgements

Vibe Bar is an independent project, but it stands on work shared by the wider
coding-agent community:

- [CodexBar](https://github.com/steipete/CodexBar) is the primary technical
  reference for the macOS menu-bar quota experience. Several browser-cookie
  and Keychain utilities, selected provider behaviors, and the AntiGravity
  local-probe flow were adapted from or reimplemented with reference to it.
- [CC Switch](https://github.com/farion1231/cc-switch) informed the unified
  Skills workflow and remains an interoperability reference for existing
  cross-agent skill layouts. Its usage statistics page — the request log
  with per-request speed and first-token timing, and the provider / model
  breakdowns — is the reference the Workbench's Usage page measures
  itself against.
- [Magpie](https://github.com/yetone/magpie) is the reference for much of
  the Workbench beyond quota. Its session reader and session conversion
  between agents, the Library's resource model (source, agent assignment,
  and ownership of each change, including hooks, managed instruction
  blocks and the read-only inventory of what an agent ships itself), the
  habit of honouring an agent's own config lock and keeping a last good
  copy of every state file, the text-first shape of the MCP session tools,
  the idea of serving shared memory to agents over MCP, and the layout of
  its usage pages all informed the corresponding parts of Vibe Bar; see
  [docs/agent-library.md](docs/agent-library.md) and
  [docs/memory-engine.md](docs/memory-engine.md). Vibe Bar reimplements
  these natively and differs where it must: memory lives in an Obsidian
  vault the user binds, and nothing is routed through a relay.
- [CodexBar compatibility notes](docs/CODEXBAR-COMPATIBILITY.md) record the
  provider migration boundary, the read-only bridge, and what its CLI does.
- [CLIProxyAPI](https://github.com/router-for-me/CLIProxyAPI) and its ecosystem
  informed our understanding of multi-provider CLI account and quota
  workflows. Vibe Bar does not embed, launch, or require CLIProxyAPI.
- [ccusage](https://github.com/ccusage/ccusage) informed local session-cost
  parsing and pricing semantics.
- [LiteLLM](https://github.com/BerriAI/litellm),
  [models.dev](https://github.com/anomalyco/models.dev), and
  [Portkey Models](https://github.com/Portkey-AI/models) maintain the public
  model-pricing catalogs Vibe Bar refreshes and merges for cost attribution.
  [AstroQore VibeBar Model Pricing](https://github.com/AstroQore/vibebar-model-pricing)
  carries the small Vibe Bar-specific supplement layer, plus the few
  corrections that outrank a wrong public price.

Vibe Bar also directly uses
[SweetCookieKit](https://github.com/steipete/SweetCookieKit) for local browser
cookie access and [Sparkle](https://github.com/sparkle-project/Sparkle) for
signed app updates. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for
the relationship and license details; complete applicable license texts live
under [Resources/ThirdPartyLicenses](Resources/ThirdPartyLicenses) and are
included in packaged app bundles. These projects are independent from Vibe
Bar; acknowledgement does not imply affiliation or endorsement.

## License

Vibe Bar is licensed under the
[GNU Affero General Public License v3.0 only](LICENSE).

The sync kernel in [`Sources/VibeBarSyncKit`](Sources/VibeBarSyncKit) is the
one exception: that directory is licensed under the
[Apache License 2.0](Sources/VibeBarSyncKit/LICENSE), so other clients can
share the protocol layer. A contribution to that directory is made under
Apache-2.0; a contribution anywhere else is made under AGPL-3.0.

## Star History

<p align="center">
  <a href="https://star-history.com/#AstroQore/vibe-bar&Date">
    <img src="https://api.star-history.com/svg?repos=AstroQore/vibe-bar&type=Date" alt="Star History Chart">
  </a>
</p>
