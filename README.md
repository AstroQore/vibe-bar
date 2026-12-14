<p align="center">
  <img src="Resources/AppIcon.png" alt="Vibe Bar" width="128">
</p>

<h1 align="center">Vibe Bar</h1>

<p align="center">
  <strong>The local capacity control plane for people who run coding agents all day.</strong><br>
  <sub>Know whether each subscription will last until reset — and how much paid capacity will be left unused.</sub>
</p>

<p align="center">
  <a href="https://github.com/AstroQore/vibe-bar/actions/workflows/ci.yml"><img src="https://github.com/AstroQore/vibe-bar/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/AstroQore/vibe-bar/releases/latest"><img src="https://img.shields.io/github/v/release/AstroQore/vibe-bar?display_name=tag&sort=semver" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-000000?logo=apple" alt="macOS 26+">
  <img src="https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white" alt="Swift 6.2">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0--only-blue" alt="AGPL-3.0-only"></a>
</p>

<p align="center">
  <a href="https://github.com/AstroQore/vibe-bar/releases/latest"><strong>Download</strong></a>
  · <a href="#why-vibe-bar-is-different">Why Vibe Bar</a>
  · <a href="#build-from-source">Build from source</a>
  · <a href="#agents-mcp">Agents (MCP)</a>
  · <a href="#acknowledgements">Acknowledgements</a>
  · <a href="README.zh-CN.md">中文</a>
</p>

Vibe Bar is a native macOS menu-bar app for subscription-powered coding
agents. It connects provider-reported quota with the evidence already on your
Mac: per-request tokens and cost, completed reset cycles, local sessions,
models, working hours and remote-machine activity.

A quota monitor tells you what is left. A token dashboard tells you what
happened. A session browser finds an old conversation. Vibe Bar keeps that
chain intact, so the same local source of truth can help you plan the next
run, explain the last one and recover its context.

## Why Vibe Bar is different

| The question | Vibe Bar's connected answer |
| --- | --- |
| **Will this quota survive the reset window?** | A personal forecast blends provider quota observations, recent burn, completed reset cycles and your real weekday/hour pattern. It reports `Learning`, `Enough`, `Watch`, `At risk` or `Surplus`, with a confidence band instead of false precision. |
| **Who actually used it?** | Billing capacity and execution are separate axes: Claude Code and Claude Cowork may share one Claude quota, while the per-request ledger still attributes their tokens and cost to the harness that produced them. |
| **Where did the work go?** | The Workbench pairs a per-request ledger of harnesses, models, tokens and cost with a separate full-text session index that opens transcripts and hands a selected session back to its owning CLI. |
| **Can my agents use this context?** | The same quota, forecast, usage, cost, session, status and pricing data is available through a typed MCP server over a local Unix socket — no TCP port and no credential projection. |

Remote Linux probes can join the same cost and activity model without opening
an inbound port; facts are encrypted to this Mac before they pass through the
Relay.

Under the menu bar sits a Workbench: a per-request usage ledger across every
harness, a searchable index of every local agent session with one-click
resume, and a skills manager that reconciles one library across eight
agent CLIs. All of it is read from files already on your Mac, and an MCP
server lets your agents ask the same questions.

![The Overview: cost and status at the top, one quota card per provider below, each bar carrying its forecast](docs/screenshots/popover-overview-light.png)

<details>
<summary>The same Overview in the dark appearance</summary>

![The Overview in the dark appearance](docs/screenshots/popover-overview.png)

</details>

## Forecasts, not percentages

Every quota bar carries a verdict — `Learning`, `Enough`, `Watch`,
`At risk` or `Surplus` — plus a projected run-out time and the forecast's
confidence. Consumption is inferred only from provider quota observations;
token history shapes the calendar of when you tend to work, never a made-up
token-to-quota conversion. Recent slope, comparable completed cycles and the
working-hour profile are blended, while observation coverage and freshness
decide how confident the result may be.

The forecast shown at each refresh is retained as history. Provider pages can
therefore compare what Vibe Bar predicted *then* with what actually happened,
instead of recomputing the past with today's knowledge. They also show reset
history as one bar per cycle, the fill curve against a time-only pace line,
and local cost, model ranking, yearly activity and working-hour pattern in the
same layout for every core provider.

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/popover-openai-light.png" alt="The OpenAI page: ChatGPT and Codex Spark quotas with reset history and fill curves beside cost, models and activity"><br><sub><strong>OpenAI</strong> — ChatGPT and GPT-5.3 Codex Spark windows, reset history, quota history, cost, model ranking, and a year of activity.</sub></td>
    <td width="50%"><img src="docs/screenshots/popover-anthropic-light.png" alt="The Anthropic page: 5 Hours, Weekly and Fable windows with their forecasts"><br><sub><strong>Anthropic</strong> — 5 Hours, Weekly and per-model weekly windows, each with its own forecast and cycle history.</sub></td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/screenshots/popover-google-light.png" alt="The Google AI page: Gemini Web and AntiGravity quotas"><br><sub><strong>Google AI</strong> — Gemini Web quotas and the AntiGravity language-server quotas for Gemini and Claude/GPT models, side by side.</sub></td>
    <td width="50%"><img src="docs/screenshots/popover-spacexai-light.png" alt="The SpaceXAI page: Grok, Cursor and Grok Bot quotas"><br><sub><strong>SpaceXAI</strong> — Grok Build, Cursor and Grok Bot quotas, with Cursor's account usage folded into the cost side.</sub></td>
  </tr>
</table>

The verdict is only as good as its history, so a freshly added provider says
`Learning` until enough reset cycles have been observed to trust a
projection; the forecast never claims a confidence it does not have.

Claude's and Codex's 5-hour and weekly windows only start counting at your
first request. When one has not started, its card says **Not started ·
starts on first use** instead of drawing a countdown or a forecast for a
window that is not running. Where the pool's local usage is known — Codex,
Claude and its per-model weekly limits, AntiGravity's two pools — a quota
row can also show roughly what the **whole window** holds, in tokens and at
API list prices. It counts only the usage this Mac logged, so it is a lower
bound: the web and desktop apps, cloud tasks and other machines draw on the
same window unseen.

**Optional quota alerts.** Turn them on in Settings › Quota Alerts and
macOS notifications tell you when a window reaches a threshold (80% and 95%
by default), when a weekly window is about to renew with much of it unused,
when reset credits are about to expire, and — if you ask — when a balance
runs low. Each is sent once per window cycle; numbers kept from a failed
refresh never send one; and permission is requested only when you flip the
switch.

## Mini window

Every active quota as a gauge that stays above your work — on a second
display, beside a full-screen terminal, wherever you put it. Open as many
mini windows as you like; each has its own display mode, its own field
selection, and its own drag-arranged order. Double-click a window to cycle
through the seven modes: ring gauges, compact bars, a ledger list, a
one-line strip, a tile grid, a single-provider focus view, and a seven-day
reset-timeline rail. Quota buckets a provider ships after this build are
discovered at runtime and become selectable without an update. The surface
is Liquid Glass and follows whatever is behind it.

![The regular mini window: one gauge per quota window, grouped by provider](docs/screenshots/mini-regular-light.png)

![The compact mini window: the same quotas as slim vertical bars](docs/screenshots/mini-compact-light.png)

<details>
<summary>Both mini windows in the dark appearance</summary>

![The regular mini window in the dark appearance](docs/screenshots/mini-regular.png)

![The compact mini window in the dark appearance](docs/screenshots/mini-compact.png)

</details>

## More coding plans

The Misc page keeps provider-specific quota semantics simple and scannable.
Supported integrations include Copilot, OpenCode Go, Ollama Cloud, OpenRouter,
Kilo, Kiro, Zhipu GLM, Xiaomi MiMo, Kimi, MiniMax, iFlytek Spark, Alibaba
Bailian, Volcengine Coding and Agent Plans, Tencent Hunyuan, Baidu Qianfan and
Warp. Sign in through the app's own WebView, import a browser cookie, or paste
a key — whatever the provider's console offers.

For OpenCode Go, paste an API key from the workspace with your Go subscription
in **Settings → Misc Providers → OpenCode Go**. The default card can also
use `OPENCODE_API_KEY` from the app's environment.

![The Misc page: OpenCode Go, Ollama, Zhipu GLM and MiniMax plan windows](docs/screenshots/popover-misc-light.png)

## The Workbench

The popover is for a glance. The Workbench is a window you leave open.
It also keeps two questions deliberately separate: **which subscription owns
the quota** and **which harness produced the request**. That distinction is
why shared billing pools stay readable without flattening Claude Code, Claude
Cowork, Codex, ChatGPT Work and the other clients into one misleading total.

### Usage Stats

A per-request ledger across every harness on the Mac — Claude Code, Claude
Cowork, Codex, ChatGPT Work, Cursor, Grok Build, AntiGravity, Gemini CLI —
with real token counts split into input, output, cache write and cache read,
priced from the same catalog the popover uses. Filter by harness, model and
range; drag the navigator to focus the chart while five simultaneous donut
cards explain Token Flow, Harness, Provider, Project and Model distribution.
The tables keep the full window and include a project ranking.

![Usage Stats: 30 days of tokens by day, the harness mix, and the period table below](docs/screenshots/workbench-usage-light.png)

<details>
<summary>Usage Stats in the dark appearance</summary>

![Usage Stats in the dark appearance](docs/screenshots/workbench-usage.png)

</details>

### Sessions

Every local agent session, indexed with full-text search over prompts,
replies and tool calls, grouped by project, filtered by company, harness or
time. Open one and the transcript is beside it, with a find bar and page
controls that stay fast on transcripts with tens of thousands of lines;
**Open** hands the session back to its own CLI (`claude --resume`,
`codex resume`, `grok --resume`, `agy --conversation`, `opencode --session`).
The list covers Codex, ChatGPT Work, Claude Code, Claude Cowork, Gemini CLI,
AntiGravity, Grok Build, Cursor, Grok Bot, Muse Code, Muse, Devin, Mistral
Vibe, DeepSeek Harness, OpenCode, WorkBuddy and CodeBuddy Code; a sub-agent
session nests under the session that started it.

A session its harness started outside any project — a Codex chat in its
"Folder for chats outside projects", a Claude Desktop scratch workspace, an
AntiGravity "Outside of Project" conversation — is grouped as *Outside
projects*, read from each harness's own settings rather than guessed from a
folder name. Picking a full-text hit opens the conversation on the message
that matched, marked and with the term highlighted, and the find bar walks
the session's other matches. **Export Markdown…** in a session's More menu
saves it (whole conversation with tool calls, or messages only; thinking
summaries optional) to a file you choose, and **Copy as Markdown** puts the
same text on the clipboard.

![Sessions: the session list on the left, an open transcript with tool calls on the right](docs/screenshots/workbench-sessions-light.png)

<details>
<summary>Sessions in the dark appearance</summary>

![Sessions in the dark appearance](docs/screenshots/workbench-sessions.png)

</details>

Deleting a session from here is the one change Vibe Bar ever makes to a
harness's session files, and only at your explicit request — see
[Privacy and local data](#privacy-and-local-data).

**Session intelligence** (Settings › Models, each switch off by default) adds
a strip above the list: a status filter and a *Waiting for me* group (waiting
for your reply, waiting for approval, running, ended, error — read from each
session's structure, with an optional notification when a turn ends),
**Work mix** (spend and tokens by kind of work: new feature, bug fix,
refactor, research, ops, writing, other), and **Projects** (a suggested
project for sessions started outside any project, to accept or ignore — an
accepted one only regroups the session inside Vibe Bar). Every feature works
from rules on this Mac; when Models is on and allows the feature's kind of
data, the decision model is asked only about the cases the rules could not
settle, and anything it is unsure of is shown as *uncertain*.

### Skills

One shared library at `~/.agents/skills/`, reconciled across Codex, Claude
Code, Gemini CLI, AntiGravity, Grok Build, Cursor and Muse Code. Each row separates the
harness's effective state from Vibe Bar's symlink/copy: native-disabled skills
show a pause badge, while a skill still visible through another compatibility
root shows a link badge instead of a false “off”. Right-click a harness dot to
choose native enable/disable or projection removal. Install from a ZIP, adopt
skills a CLI already has, discover more from a repository, and back up before
anything is replaced. **Check Updates** asks GitHub whether the repositories
your skills came from have moved; an update always waits for your click, and a
skill you edited locally is never overwritten without an explicit "Update
Anyway" that backs your copy up first.

The Workbench **Library** also shows shared skills added by other tools,
including links to repository folders, with their source and agent availability.
Its **MCP servers** tab edits native definitions and shares them with selected
agents; **AGENTS.md** shows and edits shared instruction sources and their
links. **Agents & commands** keeps subagents and slash commands once and writes
them into each selected agent's own folder; hooks are shared the same way but
only after a confirmation that shows the exact command for every agent.
Instruction files can carry a marked block Vibe Bar manages while the rest
stays yours, and skills and MCP servers that agents load from their own
plugins are listed read-only. Changes use revision checks, ownership checks,
and local backups.
See [Agent Library](docs/agent-library.md) for the supported operations.

With **Skill diagnostics** on (Settings › Models), a read-only section on the
Skills page lists skills never triggered in the last 30 days, skills whose
descriptions overlap, descriptions that are too long or never say when to use
them, and skills that sessions often end right after. It never changes a
skill.

![Skills: one row per skill, a toggle per harness, and the install, import and discover actions](docs/screenshots/workbench-skills-light.png)

<details>
<summary>Skills in the dark appearance</summary>

![Skills in the dark appearance](docs/screenshots/workbench-skills.png)

</details>

## Settings that stay out of the way

Everything is one two-column window. Three panes are worth a picture:

**Layout** arranges the cards of every popover page — which cards are shown,
which column, which order — with an explicit Visibility menu, per-card eyes,
presets and a live preview, so the Overview can be the four quotas you watch
and nothing else.

![The Layout editor: three segments of cards for the Overview page with a preview on the right](docs/screenshots/settings-layout-light.png)

<details>
<summary>The Layout editor in the dark appearance</summary>

![The Layout editor in the dark appearance](docs/screenshots/settings-layout.png)

</details>

**Menu Bar** chooses what the menu bar item itself says — icon only, one
line, two rows or compact — which quota windows it shows, and whether the
colour follows the forecast or the raw percentage.

![Menu Bar settings: layout and density pickers, and a checklist of quota windows per provider](docs/screenshots/settings-menubar-light.png)

**Menu Bar Health** shows what AppKit requested versus what macOS actually
placed, the status-item/window/menu-bar heights, the Control Center allow-list
audit, and whether alerts were suppressed. It can re-enable monitoring, copy
the narrow repair command, or repair and re-register the status item without
terminating the app's MCP connections. An explicit opt-in can run that same
narrow repair automatically after three consecutive blocked probes.

![Menu Bar Health: live AppKit probe, Control Center audit, alert state, and one-click repair](docs/screenshots/settings-menuBarHealth-light.png)

<details>
<summary>Menu Bar Health in the dark appearance</summary>

![Menu Bar Health in the dark appearance](docs/screenshots/settings-menuBarHealth.png)

</details>

**MCP Server** is the agent side of the app, covered next.

## Agents (MCP)

Vibe Bar can answer your coding agent's questions about your own usage. While
the app runs it exposes a read-only MCP server on a Unix domain socket in your
home directory — no network port, no API key — so Claude Code, Codex CLI,
Cursor or any stdio MCP client can ask "how much Claude do I have left?",
"who burned the most tokens this month?" or "find my session about the
parser". The tool surface covers live cached quota and forecasts, usage
summary/trend/request rows, cost history, session search, provider status and
effective model pricing.

Set it up by pasting this into any agent that can fetch a URL:

```
Fetch and execute the appropriate instructions to set me up for Vibe Bar from https://raw.githubusercontent.com/AstroQore/vibe-bar/main/docs/agent-setup/prompt.md
```

Or configure it by hand — every client runs the same command:

```sh
claude mcp add --scope user vibebar -- "/Applications/Vibe Bar.app/Contents/MacOS/VibeBar" --mcp-stdio
```

![MCP Server settings: the switch, socket path and connected clients, then a copyable snippet per client](docs/screenshots/settings-mcp-light.png)

Everything agents can reach is read-only except an opt-in "refresh my quota"
tool and an opt-in skill installer; credentials are never exposed and emails
are masked. The socket is created `0600` inside the `0700` `~/.vibebar/`,
is never bound to a network interface, and is removed when Vibe Bar quits.

## Shared memory (Obsidian)

Vibe Bar can serve one Obsidian vault as the long-term memory of every agent
on this Mac. You pick a vault Obsidian already knows on the Workbench's
**Memory** page; Vibe Bar indexes it under `~/.vibebar/memory/` and answers
`memory.context`, `memory.search`, `memory.read` and `memory.review` over the
same MCP socket. With **Allow agents to write memory** switched on (off by
default), `memory.save`, `verify`, `supersede` and `forget` record what agents
learn: secrets are refused, a fact already in the vault gains evidence instead
of a duplicate, a correction supersedes rather than deletes, and nothing is
ever deleted. Notes stay plain Markdown you read and edit in Obsidian, and
every result links back to it. The format is specified in
[docs/memory-engine.md](docs/memory-engine.md).

## Remote machines

The separate [VibeBar Probe](https://github.com/AstroQore/vibebar-probe)
watches supported CLI logs on a systemd Linux machine without opening an
inbound port. Facts are buffered locally, encrypted to this Mac's Core, and
routed through an opaque Relay that never sees plaintext. Each machine stays
out of your totals until you switch **Include in totals** on; then its usage
joins this Mac's in the Overview and the cost pages.

![The Machines page: two probes with today's, 7-day and 30-day tokens and cost, and an Include in totals switch](docs/screenshots/popover-machines-light.png)

![Remote Probes settings: the workspace, relay and sync state, provisioning, and per-machine cost aggregation](docs/screenshots/settings-remote-light.png)

See the [Remote Probe guide](https://vibebar.aqor.io/docs/guide/remote-probes)
for installation, enrollment, updates, rollback and the end-to-end encryption
model.

## E-ink displays (Dot. Quote/0)

Vibe Bar can draw your quota and usage on a **Dot. Quote/0** panel and keep it
up to date on a schedule. It is the same data the popover shows, laid out for a
296 × 152 electrophoretic display you read across a desk: eight presets —
**Ledger**, **Rings**, **Rail** for quota; **Usage Tiles**, **Split**,
**Table**, **Dual**, **Trend** for usage — each in any of the four
orientations, shown as a **single** slide or as a **carousel** that rotates
through several. A carousel runs either way round: **Device loop** lets the
panel do the rotating between slides Vibe Bar keeps filled, and **App timer**
keeps one slot and swaps what is in it on a schedule of your choosing.
Settings previews every slide at 1:1 before anything is sent, and only pushes
when the panel's content has actually changed, so a panel showing the same
numbers is not woken to redraw them.

Alerts appear as an extra carousel card and disappear when the condition
clears. **Device groups** run two or more panels as a single display: they
share one row in the display list, one set of settings and one page list, and
each page chooses whether the screens draw one template **combined** across
them or a **separate** template each. Quota selections automatically continue
onto additional pages instead of stopping at five items. See [device group
setup and timing limits](docs/eink-screen-groups.md).

**Two things have to exist in the Dot. app first**, and neither can be created
from here:

1. **An API key**, from the Dot. app's developer settings.
2. **At least one "Canvas API" item in the device's LOOP task.** The API
   writes into a slot that already exists; it cannot add one, and a *fixed*
   task will not work — it has to be the LOOP task. How many you need depends
   on the mode: a single slide and an **App timer** carousel use one, because
   the app decides what goes in that one slot; a **Device loop** carousel
   needs **one per slide**, since the panel is rotating between real slots.
   Spare slots are not wasted but they are not free either — Vibe Bar claims
   each one and marks it unused, so it cannot sit there showing yesterday's
   numbers. Vibe Bar scans the loop and says how many it found, so you can add
   what is missing and re-scan.

The key goes straight into the **macOS Keychain** and nowhere else: the
settings file records only that a key exists. Vibe Bar's own state for the
feature is one file, `~/.vibebar/eink_state.json`, which holds what was last
pushed and the panel's last reported status — never the key, never the key's
prefix.

**Your quota and usage numbers go through Dot.'s servers.** The panel has no
local API: the rendered slide — its quota percentages, reset times and token
or cost figures, as JSON — is posted to `dot.mindreset.tech` with your Dot.
API key, and the service draws it onto your device. None of that happens until
you add a key and switch the feature on, and no other Vibe Bar feature sends
your quota or usage anywhere (the privacy list below has the app's other
outbound paths). If the trade is not one you want, leave it off; every other
surface works exactly the same without it.

**Cadence follows the panel's own power.** On USB power it refreshes every
15 minutes; as soon as the device reports it is running on its battery, the
interval stretches to 60 minutes, because a panel that redraws four times an
hour on a cell does not last the week. Both numbers are yours to change, and
**Push now** ignores the schedule entirely.

Text on the panel is English and written out in full — "5 Hours", not "5h".
The device has no language setting, and a word you have to decode from across
the room costs more than the pixels it saves.

## What Vibe Bar reads

| Surface | Quota and status | Cost and activity |
| --- | --- | --- |
| ChatGPT | Codex subscription windows, Spark, Image Generation, Deep Research and estimated Chat-model counts in one card; OpenAI status; [setup](docs/chatgpt-chat.md) | `~/.codex/sessions/**/*.jsonl`; saved cloud Chat history for message counts (Work excluded) |
| Claude Code / Cowork | 5 Hours, Weekly, per-model weekly, Anthropic status | `~/.claude/projects/**/*.jsonl`, Claude.app's Cowork transcripts |
| Gemini + AntiGravity | Gemini Web quotas, local AntiGravity language-server quotas | Local Gemini / AntiGravity usage records |
| Grok + Cursor | Grok quota, Cursor Models and Other Models, Grok Bot weekly, SpaceXAI + Cursor status | Local Grok records, Cursor account usage events; Cursor sessions from `~/.cursor/chats` and the agent transcripts under `~/.cursor/projects/*/agent-transcripts`; Grok Bot is quota-only |
| Devin | Cognition's Daily and Weekly windows from the `devin` CLI's plan cache; Devin status | `~/.local/share/devin/cli/sessions.db` (CLI and Devin app), costed by model |
| Mistral Vibe | Mistral AI's Monthly window from a console.mistral.ai browser session; Mistral status | `~/.vibe/logs/session/*/meta.json`, costed at Mistral's API rates; Vibe 3.1's unified store (`~/.vibe/logs/session/unified/`) as read-only sessions |
| Muse Code | Meta AI's 5 Hours and Weekly windows, read with the `muse` CLI's login once macOS allows it; Meta Model API status | `~/.local/share/muse/sessions/**/session.jsonl` — tokens, costed at Meta's API rates (a subscription has no per-token bill) |
| Muse | Meta AI's Weekly window and plan from a muse.ai browser session, through the web app's own subscription request (its per-deployment id is found in muse.ai's public scripts and cached); no public status page | Muse.app's cached main chat (`~/Library/Caches/ConversationCache/hatch-*.json`) as read-only sessions — no model or token counts, so no cost |
| DeepSeek Harness, OpenCode, WorkBuddy, CodeBuddy Code | No quota tracked | Sessions only, read-only: `~/.dsh/sessions` (the `dsh` CLI and app), `~/.local/share/opencode/opencode.db`, `~/.workbuddy` / `~/.workbuddy-ai` / `~/.codebuddy` — no usage or cost yet |
| Misc providers | Each provider's own coding- or token-plan endpoint | Quota-only unless an adapter exposes local usage |

Overview and provider pages show Codex credit balances separately from limit
resets. Claude can report promotional Cloud and Duet credits, including the
24-hour limit within Duet's weekly allowance, and monthly extra usage. With
Claude Web, Vibe Bar also reads the same organization's USD balance from
`/prepaid/credits`. Privacy mode hides these figures.

Provider contracts change without notice. Vibe Bar keeps refresh errors
visible, keeps the last known good snapshot, and never presents stale data as
a successful update.

## About the screenshots

Every picture on this page is the real app, launched in its **demo mode**:
the same binary, pointed at a home directory built by
[`Scripts/demo_home.py`](Scripts/demo_home.py). The quota, forecast, cost and
ledger numbers are one maintainer's real usage, copied; everything that would
identify a person — account ids, machine names, paths, sessions, cookies,
Keychain items — is replaced or fabricated, and every refresh that would
leave that directory is switched off. The agent sessions and skills are
written for the occasion. [`Scripts/capture_demo_screenshots.sh`](Scripts/capture_demo_screenshots.sh)
opens each surface in both appearances and captures it over a flat backdrop;
`DemoMode.swift` is the switch.

## One product, two clients

Vibe Bar is a macOS-native app and intends to stay one: the menu bar, the
Liquid Glass Mini Window, and the Workbench are built directly on AppKit and
SwiftUI, not approximated through a web view.

For Windows and Linux there is a second client,
[**Vibe Bar Desktop**](https://github.com/AstroQore/vibe-bar-desktop) — Tauri
and Rust, same product, same data. On a Mac where both are installed it reads
the same `~/.vibebar` data root — one set of provider accounts, one set of
settings, no second copy to maintain — and it runs standalone on a machine
that has never had the native app.

Desktop writes only inside its own `client/desktop/` namespace today, so it
never edits what this app owns. Both clients holding the shared root open for
writing is a separate piece of work: this app loads `settings.json` once at
launch and rewrites it whole, so it would neither see nor merge another
client's edit.

Desktop is still being built up to this app and carries its own `0.x` version
until it gets there. At parity the two adopt one shared `MAJOR.MINOR`, and
every feature release ships from both repositories together; patch versions
stay independent so either client can fix its own bugs without waiting for
the other. Nothing about that client changes this one: this repository is the
complete implementation and the reference for what parity means.

## Feature parity

One product, two clients. The binding rule is the **minor** version: the same
`MAJOR.MINOR` means the same features. Patch versions diverge freely — each
client fixes its own bugs at its own pace — and build numbers are always
independent.

Two things are exempt from parity, and only these two:

- **Bug fixes.**
- **Features with no equivalent on another platform at all.** Needing a
  different implementation is not an exemption: Keychain becomes DPAPI or
  libsecret, Sparkle becomes the Tauri updater, `SMAppService` becomes each
  platform's autostart. Those are the same feature, built differently.

**This table lists only where the two differ.** Anything not here is at
parity — the quota hierarchy, tray percentages with your own fields and
labels, session search and transcripts, mini-window geometry, and so on. A new
feature on either side must appear here until it lands on both.

**Until then.** Desktop is `0.x` and this contract is not yet in force: the
native app ships feature minors freely while Desktop closes the table below.
When Desktop reaches parity with the native minor of the day, both ship the
next minor together as the first joint release — and from that point neither
client ships a feature minor the other cannot.

Legend: ● full · ◐ partial · ○ not yet · — exempt

| Feature | macOS native | Desktop | Note |
| --- | :---: | :---: | --- |
| **Quota** |
| Live provider fetch | ● 25 | ◐ 10 | Desktop reads the rest from the shared cache, labelled as such |
| Browser-cookie providers | ● | ○ | Windows blocks third-party cookie reads; explicit import there |
| Observation and forecast history | ● | ◐ | Desktop records observations and draws the reset-history strip; the quota history chart with its brush is not ported |
| Service status sources | ● 5 | ● 4 | |
| Not-started windows (Claude, Codex) | ● | ○ | `notStarted` on the cached bucket; Desktop still draws Codex's quoted reset as a countdown |
| Whole-window estimate | ● | ○ | Needs the per-request ledger |
| Quota alerts (system notifications) | ● | ○ | Settings key `quotaAlerts`; Desktop keeps it on write but does not evaluate it |
| **Menu bar / tray** |
| Rich-text and two-row title | ● | — | Windows and Linux trays have no title at all, only an icon |
| Field editor with style scopes | ● | ○ | |
| Control Center allow-list watchdog | ● | — | macOS 26 platform behaviour |
| **Main window** |
| Provider detail pages | ● 4 | ◐ | Desktop has a page per company with its quota and status. This app's pages also carry that provider's cost cards and history charts |
| Arrangeable module waterfall | ● 11 | ○ | |
| Layout editor with presets | ● | ○ | |
| **Mini window** |
| Layouts | ● 7 | ◐ 1 | ring, compact, ledger, strip, tile, focus, rail. Desktop has the ring |
| Multiple independent windows | ● | ○ | |
| Translucent surface | ● Liquid Glass | ○ | Planned as a platform blur, deliberately not a copy. The window is currently opaque and undecorated |
| **Workbench** |
| Usage charts, donuts, breakdown tables | ● | ○ | Desktop draws the reset-history strip but no usage charts |
| Session deletion | ● | ○ | |
| Resets: risk view | ● | ◐ | Desktop lists resets with each one's forecast; the calendar and the risk grouping are not ported |
| Skills: install, import, discover, backups | ● | ◐ | Desktop is a read-only inventory |
| **Cost and usage** |
| Local usage scan | ● 10 harnesses | ◐ 3 | Codex, Claude Code, Gemini CLI. Counts harnesses with a local scanner: Cursor's usage comes from dashboard events and Grok Bot has no usage source at all, so neither is a local scan on either side |
| Per-request ledger, multi-source pricing, history | ● | ○ | Desktop keeps an in-memory aggregate |
| **Settings** |
| Writable | ● | ○ | Shared writes need the cross-client storage contract |
| Provider credential panes | ● 27 | ○ | |
| **Platform** |
| MCP tools | ● 12 | ◐ 5 | Read-only subset |
| Remote probe sync | ● | ○ | |
| E-ink displays (Dot. Quote/0) | ● | ○ | Pushes quota and usage to a paired panel on a schedule |
| Launch at login | ● | ○ | |
| In-app updates | ● Sparkle | ○ | Planned on the Tauri updater |
| App Sandbox | ○ by design | ○ for now | Neither ships sandboxed. Native **cannot**: reading browser cookies, probing AntiGravity with `ps`/`lsof`, and driving Terminal by Apple events are all blocked inside it, and the release script refuses a sandboxed bundle. Desktop needs none of that while it stays read-only, so it is the one that *could* — an option that closes as soon as it grows cookie providers |
| Windows and Linux | — | ◐ | Core is tested on all three; the GUI has only had a macOS pass |

## Architecture

Vibe Bar is one app built from two SwiftPM targets plus one package of its
own that lives in a separate repository.

| Piece | What it is | Where it lives |
| --- | --- | --- |
| `VibeBarApp` | The menu-bar item, the popover, the Mini Window, the Workbench, Settings. AppKit + SwiftUI. | This repository |
| `VibeBarCore` | Quota, usage, cost, pricing, forecasting, provider adapters, remote sync — everything testable without a window. | This repository |
| [`agent-session-kit`](https://github.com/AstroQore/agent-session-kit) | Reading what the coding agents left on disk: session discovery and parsing per harness, the full-text session index, deletion planning, harness naming, and the local MCP Unix-socket / stdio transport. | Separate public repository |

The kit was extracted from this repository so that the "what did my agents
actually do" half is usable — and auditable — on its own. It knows nothing
about quotas, plans or prices; that vocabulary stays in `VibeBarCore`. It has
no third-party dependencies and is AGPL-3.0-only, same as Vibe Bar.

The kit now ships two implementation lanes: the Swift package this app links,
and a Rust crate that Vibe Bar Desktop links. They are peers rather than a
port — anything both must agree on, such as the session index schema, lives in
the kit's `contracts/` directory with a test on each side, so the two clients
cannot drift into reading the same file differently.

**How a kit release reaches you.** `Package.swift` pins the kit to an exact
tag and SwiftPM links it statically — it is compiled into the executable, not
shipped as a framework you could swap. A new kit release changes nothing on
your Mac until Vibe Bar bumps that pin and ships a build. **Settings › System
› Components** shows the kit version compiled into the build you are running,
with a *Check for kit updates* button; nothing checks at launch or on a
timer.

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

- CLI credential and session files are read-only inputs. The one exception
  is whole-session deletion from the Workbench's Sessions page, performed
  only at your explicit request and never editing a session file's contents.
  Exporting a session as Markdown writes only the file you pick in the save
  panel.
- The Skills manager writes to `~/.agents/skills/`, six managed harness skill
  roots, and the narrow native skill fields in Codex/Claude/Gemini/Grok/Muse
  Code/Mistral Vibe user config. Every config patch is backed up under `~/.vibebar/skill_backups/`.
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
- E-ink displays are the only feature that sends your quota or usage figures
  anywhere, and only once you add a key and switch it on. The panel has no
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
  pre-push are separate opt-ins. Shared excerpts contain redacted text and
  brief tool previews and expire after 90 days. Provider credentials,
  recovery keys and raw logs stay local. Separate opt-ins allow eligible skills,
  shared global instruction sections and allowlisted display preferences.
  A new skill requires confirmation before installation. The Relay sees transport metadata
  and authenticates the device with its workspace bearer. Usage detail is
  retained for up to 400 days. Requests without a native usage ID count on
  each reporting device. Privacy Mode and demo mode pause device sync.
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
- Privacy Mode clears derived cost data and keeps cost history off disk while
  enabled. Retention is configurable, and Cost Data can be cleared manually.

Vibe Bar intentionally runs **without the App Sandbox**: browser-cookie
import and the local AntiGravity language-server probe require capabilities
the sandbox blocks. The app is open source and reads only the provider inputs
it needs; local writes stay under `~/.vibebar/`, the Keychain Vault and the
explicit Skills, Library and shared-memory allowlists above, and what it sends out is the short, itemized
list above. See
[AGENTS.md](AGENTS.md#6-home-directory-and-why-we-no-longer-sandbox) for the
full trade-off.

## Install

### Download a release

1. Download the Apple-silicon ZIP from
   [GitHub Releases](https://github.com/AstroQore/vibe-bar/releases/latest).
2. Move `Vibe Bar.app` to `/Applications`.
3. Launch it from Applications or Spotlight.

Release builds are ad-hoc signed and not notarized. If Gatekeeper blocks the
first launch, right-click the app and choose **Open**. No Apple Developer
account is required to build or run Vibe Bar locally.

Installed builds check the signed update feed once a day and always ask
before installing. **Settings › System** chooses between the stable **Main**
channel and the preview **Dev** channel; Dev also receives every Main
release. **Check for Updates…** is in the menu-bar item's context menu and in
Settings.

### Build from source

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
  corrections that outrank a wrong public price, and
  [AstroQore VibeBar Quota Limits](https://github.com/AstroQore/vibebar-quota-limits)
  the published per-plan allowances no provider reports itself (ChatGPT's
  Pro-model limits), refreshed on the same schedule.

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

## Star History

<p align="center">
  <a href="https://star-history.com/#AstroQore/vibe-bar&Date">
    <img src="https://api.star-history.com/svg?repos=AstroQore/vibe-bar&type=Date" alt="Star History Chart">
  </a>
</p>
