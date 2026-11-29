# Agent Library

The Workbench's Library occupies the existing Skills navigation position.
Its sidebar rows manage Skills, MCP servers, AGENTS.md, and agents & commands
(subagents, slash commands and hooks).

The design was informed by [Magpie's Library](https://github.com/yetone/magpie/tree/4f01baa65f23bf610df4ee849f0b3848d459174b/internal/library):
show the resource source, agent assignments, and the ownership of each change.
Vibe Bar applies those ideas to its shared skills root and native configuration
files, with its existing Workbench layout.

## Skills

Managed skills retain the existing install, import, update, copy, native
activation, and backup actions. Repository source badges open the repository.

Discovered shared entries are read from `~/.agents/skills` on every visible
inventory refresh, even when the registry already contains skills. They
include real directories and valid directory symlinks. A linked entry shows
both its shared path and its resolved source, with a bounded SKILL.md preview
and Finder reveal actions. The source tree is not recursively hashed.

Discovery does not add entries to `skills.json`, copy source files, create
projections, or adopt ownership. Only an explicit user action does. Adopt link
(on the row, or the linked section of Import Existing) records the link and a
receipt — its target string, resolved directory, and that directory's
device/inode — and changes nothing on disk. A link whose source lies inside,
or contains, a folder Vibe Bar writes (the shared root or a harness skills
folder) is not adoptable: its row says the link is managed elsewhere. Projections are created only when
the user then switches a harness on, and only inside the allowlisted skills
folders: always a symlink to `~/.agents/skills/<name>`, never a copy. The
external folder is never written, recursively hashed, or copied, unless the
user explicitly converts the skill to a copy (confirmed, and bounded by the
archive budget). Broken links, link cycles, missing SKILL.md, and unreadable
or oversized sources remain visible with their current state. An existing
owned registry record whose directory became a symlink is shown once through
this read-only inventory and can be adopted as a link; until then its target
does not acquire update, replace, or uninstall actions.

An adopted link is managed like any other skill: per-harness toggles, bulk
actions, and native switches. Its row menu adds Reveal Source, Re-confirm
Source, Convert to Copy, and Unlink, which replaces Uninstall: it removes the
link's projections, its native per-skill switches, and the link itself (only
while it still points where the receipt says), and backs up the link's target
string rather than the folder. When the receipt stops matching — the link was
re-pointed, broken, replaced by a folder, or removed — every write is refused
and the entry returns to the read-only inventory as "Source changed", with
Re-confirm Source (once the link is readable again) and, where the recorded
link is still the one on disk or is gone, Unlink. Re-confirming and converting
keep the skill's name: native switches are keyed by name, so a linked folder
whose SKILL.md now names a different skill is unlinked and adopted again
rather than renamed in place. The copies sheet lists a
linked skill's other copies without comparing any of them.

Availability and header counts use the same native settings and current
projection evidence. A harness that reads the shared root can see a discovered
skill without an extra link; a native disable is reported separately. Bulk
operations select managed registry entries, adopted links included. Import
Existing is the explicit action for bringing supported real shared directories
under management, and lists shared links for adoption, unchecked by default.

## MCP servers

The inventory names the source configuration file, transport, and agents with
the same configuration. It displays redacted metadata rather than arguments,
environment values, or headers. Merely sharing a name does not mean two
agents have the same definition.

Add and Edit use a form for the name, target agent, transport, command or URL,
arguments, environment, and headers. Arrays and maps use local JSON fields.
Unknown provider fields remain in the private editing snapshot and are
preserved; internal fields are never exposed as user-editable settings.
Definitions whose canonical field types cannot be interpreted safely are
read-only in the editor.

Sharing selects individual target agents. The dialog captures their revisions
when it opens, and Core verifies those revisions before applying changes.
Conflicts, unsupported conversion, and changed targets produce actionable
messages. Configuration is separate from network health: opening Library
does not start a command or perform an MCP handshake.

Below the Library's own servers, *Loaded by the agent* lists the MCP servers
that agents' plugins bring (Claude Code, Codex and Antigravity plugins) with
the agent, the plugin and the transport. These rows have no circles and no
editor: the agent loads them itself, and Vibe Bar never reads their URLs,
headers, environment or tokens. The Skills page shows plugin skills the
same way, under its built-in rows.

## AGENTS.md

The shared source is `~/.agents/AGENTS.md`. A missing source opens an empty
creation draft that can be saved before linking agents to it. The inventory
and editor show logical and resolved paths plus the agents sharing that
resolved source. Editing through an agent link therefore visibly identifies
the shared file that changes.

Codex override precedence is shown when an active AGENTS.override.md exists.
Unsupported global instruction targets are reported explicitly. Linking uses
Core's conflict and revision checks. Existing user links are reused without
being claimed; Remove Link is available for projections owned by Vibe Bar and
restores their backed-up prior state. Grok Build (`~/.grok/AGENTS.md`) and
Mistral Vibe (`~/.vibe/AGENTS.md`) link like the others; Grok also reads
`~/.claude/CLAUDE.md` while its `compat.claude.agents` switch is on, which
the Claude Code card notes, because linking both files makes Grok read the
shared text twice.

*Managed blocks* keep one marked section inside an instruction file, between
`<!-- vibebar:begin <id> -->` and `<!-- vibebar:end <id> -->`; the rest of
the file stays the user's. New block asks for an id, the content and the
files to write it into, listing for each file every agent that reads it —
a file linked to the shared source writes into that source and stays a
link. A block someone else wrote or edited is shown as theirs and is not
changed; files with broken markers are flagged and not written.

## Agents & commands

One sidebar row holds subagents, slash commands and hooks. A subagent or
command is kept once in the Library and has a brand circle for each agent
that can read it: Claude Code, Codex and Grok Build for subagents; Claude
Code and Cursor for commands. Switching a circle on writes the agent's own
file; switching it off removes a copy Vibe Bar wrote, after a backup. A
circle's tooltip names the fields a copy there will not carry (for example
`model` and `tools` from a Claude Code subagent going to Codex). Editing a
definition updates the copies Vibe Bar still owns; a copy the user changed
shows as different and is left alone, as is any file of the same name Vibe
Bar did not write.

Files the agents already have are listed under *Found in agents*. Adopt
records one as a Library definition without moving or rewriting it, after
which it can be shared like any other. Codex's retired custom prompts are
listed but cannot be adopted.

Hooks are kept the same way, with stricter rules because an agent runs them
on its own. A hook has a name, an event — a portable one (turn end, before
or after a tool, prompt, session start) mapped to each agent's own name, or
one agent's own event — an optional matcher for own events, the command and
a timeout. Claude Code, Codex and Cursor can receive hooks. Saving writes no
agent file. Clicking a circle (or Share…) opens a confirmation listing, per
agent, the file, event, matcher, timeout and the full command exactly as it
will be written; nothing is written until the user confirms that sheet, and
every share or removal asks again. A Codex hook then shows *waiting for your
approval in Codex*: Codex runs new or changed hooks only after the user
reviews them there, and Vibe Bar never approves them. An entry the user
edited becomes theirs and is left alone.

Hooks already in each agent's file are listed below, per file, with event,
matcher, handler type and a redacted command summary. Vibe Bar never runs a
hook.

Every mutation is an explicit user action through AgentLibraryService. The
Core format mappings, backups, receipts, and write boundaries are documented
in [agent-library-core.md](agent-library-core.md). Automated verification and
review demos use synthetic homes, including synthetic linked skill sources.
