# Agent Library Core

The Core service manages selected user-wide MCP definitions and global
instruction files. It performs no server execution, discovery handshake,
automatic sync, repository scan or instruction execution.

Its public entry point is:

```swift
let library = try AgentLibraryService(homeDirectory: syntheticHomeURL)
let inventory = await library.mcpInventory()
let instructions = await library.instructionInventory()
```

The caller must inject a home. Tests inject temporary synthetic homes;
there is no implicit real-home default in this service. The host chooses
when to read a real home and expose a mutation to the user.

## Fixed paths and formats

| Target | MCP file | Global instruction file |
| --- | --- | --- |
| Codex | `.codex/config.toml`, `mcp_servers` tables | `.codex/AGENTS.md` |
| Claude Code | `.claude.json`, `mcpServers` | `.claude/CLAUDE.md` |
| Cursor | `.cursor/mcp.json`, `mcpServers` | No verified file; unsupported |
| Gemini CLI | `.gemini/settings.json`, `mcpServers` | `.gemini/GEMINI.md` |
| Grok Build | `.grok/config.toml`, `mcp_servers` tables | Uses Claude compatibility; no separate file |
| Antigravity | `.gemini/config/mcp_config.json`, `mcpServers` | Reads Gemini CLI's `.gemini/GEMINI.md`; no separate file |

Antigravity's MCP file is shared by the desktop app and the `agy` CLI. The
legacy `.gemini/antigravity/mcp_config.json` is outside the allowlist: it is
neither read nor written, and a link to it is refused. `.gemini/GEMINI.md`
stays a single Gemini CLI row with a single receipt;
`AgentLibraryTarget.instructionHost` / `instructionReaders` let the UI say
that Antigravity reads it too, without a second path, write or receipt.

The canonical shared instruction file is `.agents/AGENTS.md`.
Codex's non-empty `.codex/AGENTS.override.md` is reported as a higher
priority override and is never silently replaced.

These paths are relative to the injected home. Environment overrides,
project files and other locations are outside this implementation.
Symlinks may resolve only to known files in the same resource allowlist.
An absolute link that spells the home another way (`/private/var/…` for
`/var/…`, as `realpath` and some tools write it) is the same in-home path
and is normalised before that check; it grants no wider access.
Instruction links cannot lead to MCP configuration files. Directory links,
loops, destinations outside the home and arbitrary in-home files are refused.

## Inventory and explicit editing

`mcpInventory()` returns file status/revision and definition summaries.
Rows for one server name share a `groupID` (a digest of the real name, so
redaction cannot merge different servers), and `unsupportedTargets` names the
targets the definition cannot be shared into, with the code the share would
fail with, from the same validation and conversion the write uses.
`AgentMCPGroup.groups` and `AgentLibraryShareState.instructionStates` turn
an inventory into per-target switch states (shared, linked, differs, off,
unavailable) for the UI.
Summaries contain target, transport, redacted descriptive counts, same-name
peers, equal-content peers and projection ownership. Commands, arguments,
environment values, endpoints, headers and unknown-field values are absent.
The display name is redacted; `operationName` is an opaque lookup token
accepted by read, share and delete. It is not a server name for creation.

`readMCPDefinition(target:name:expectedRevision:)` is an explicit editing
operation. Its returned `AgentMCPDefinition` is Codable and contains the
canonical transport fields plus the original native `rawFields`.
These values may contain credentials and belong only in the selected
editor or source-copy operation. They must not be logged, projected into
normal inventory, sent to a model or included in diagnostics.

Standard fields are edited through `command`, `args`, `environment`,
`url`, `headers` and `transport`. Unknown native fields remain in
`rawFields`. JSON integers retain signed/unsigned 64-bit types instead of
being converted through Double. Unrecognized TOML expressions are opaque:
same-target edits preserve them; changing or migrating them is refused.

The preserving TOML editor regenerates only assignments in the selected
server's table group. Other tables, comments and multiline global
instructions remain unchanged. It does not pretend to be a complete TOML
implementation: ambiguous tables, unsupported MCP inline-table layouts,
unsupported expressions and malformed selected definitions return errors.

## Mutations and sharing

Public operations:

- `saveMCPDefinition(target:definition:expectedRevision:replaceExisting:)`
- `deleteMCPDefinition(target:name:expectedRevision:)`
- `shareMCPDefinition(source:name:sourceRevision:targets:)`
- `readInstruction(id:expectedRevision:)`
- `saveInstruction(id:text:expectedRevision:)`
- `linkCanonicalInstructions(targets:)`
- `removeInstructionProjection(target:expectedRevision:)`
- `restoreBackup(id:expectedRevision:)`

Revisions identify current file content and any leaf symlink chain.
A missing file has revision `missing`. A mutation re-reads and compares
the expected revision, preserves a private backup, checks the baseline
again, and atomically replaces the selected file. Writes never execute the
configured server command or contact its URL. Unselected targets stay intact.

Sharing takes target revisions captured when the user selects them.
An existing different same-name definition is a conflict. A definition
previously shared by this service can be updated when its current content
still matches the last owned write fingerprint. A user or another tool's
change withdraws that permission. A pre-existing equal definition is reused
without claiming ownership.

An actual direct MCP edit or deletion persistently revokes the incoming
receipt for the selected target/name before changing its native configuration.
Recreating the definition or returning to its former values does not restore
that permission. Editing a source keeps the outgoing receipts for its other
destinations, so unchanged Library-owned copies can still be updated.
A whole-config backup restore conservatively revokes every incoming MCP
receipt for that target; other targets and their native files stay intact.
Restoring an instruction projection leaf similarly withdraws its own receipt,
without withdrawing permissions for other leaves or shared-source edits.

Invalid input, conflicts and stale revisions fail before revocation. If
revocation cannot be persisted, the native mutation is aborted. If a later
backup, revision check or native write fails, the withdrawn permission stays
withdrawn and the operation reports failure; it does not roll back over a
concurrent native-file change. Shared writes use the same withdrawal order
and publish new ownership only after a successful native write, using freshly
read receipts rather than resurrecting an earlier snapshot.

MCP projection receipts store source, target, name and content fingerprint
under `.vibebar/agent_library/mcp_projections.json`; they contain no command,
environment or header payload. Conversion uses native fields: Codex
`http_headers`, Grok/Claude/Cursor/Antigravity `headers`, Gemini HTTP
`httpUrl`, Gemini SSE `url`, and explicit `type = "sse"` for Grok. Codex SSE is
refused. Antigravity has no `type` field and no SSE: its remote `url` is
Streamable HTTP. The legacy `serverUrl` is read as the same URL (both keys
with different values are ambiguous and read-only), a write always emits
`url` and drops `serverUrl`, and an SSE definition is refused as
`unsupportedTransport` — reported up front in `unsupportedTargets` — rather
than written as HTTP. Grok's confirmed server-name rules apply to new definitions and
sharing; invalid existing rows remain readable and deletable.

Equal-semantics fields `enabled`, `startup_timeout_sec` and
`tool_timeout_sec` can move between Codex and Grok. Explicit
`enabled = false` is refused for targets without a verified equivalent;
`enabled = true` may map to their default. Other target-specific metadata
has no assumed meaning and cannot be silently dropped during conversion.

Claude Code rewrites `.claude.json` whole and serialises its own saves with
a proper-lockfile lock: a directory at the file's real path plus `.lock`,
taken with `mkdir`, touched while held and removed with `rmdir`, and
considered abandoned after 10 seconds without a touch. `ClaudeConfigLock`
takes the same lock around every `.claude.json` write and restore, so the
final re-read, revision check, backup and atomic rename cannot interleave
with a Claude Code save. It polls every 100 ms for up to 5 seconds, takes over
a stale directory, touches its own every 2 seconds, removes only the
directory it made (by device and inode) and fails with `targetBusy` on
timeout without writing. A missing parent folder means there is no lock to
wait for. The lock sits beside the resolved, allowlisted file after the
same ancestor checks, a link standing in its place is never followed or
removed, and no other target takes a lock. The wait blocks only the
`AgentLibraryService` actor, never the main thread.

Selected targets are processed individually. Results report changed targets,
unchanged targets, per-target error codes and backups. A partial failure
does not masquerade as an all-target success.

## Instruction source and ownership

Inventory exposes logical and resolved paths without executing or
interpreting the text. Editing a selected valid link edits its displayed
shared source, affecting every agent that reads that source, while retaining
the link. Canonical text can be created when its revision is `missing`.

Each instruction summary reports `linkDestination` (the leaf link's own
text) and `sharesCanonical`: the agent's link chain ends where the canonical
file's chain ends — absolute or relative, any file name, several hops, or
the canonical file linking back to the agent's file. This is path identity
only and is computed without reading either file, so a chain that ends at
an unmanaged in-home source (for example a notes vault) is still shown as
shared, with the destination path, while reading and writing through it stay
refused as `unsafePath`. Recognising a share grants no ownership.

Existing links to the canonical source are reused without acquiring
ownership. A canonical file already pointing to an agent's own source is
also reused; a reverse link would create a cycle. Different pre-existing
text or a different shared-source link remains a conflict.

New canonical projections receive a private receipt and backup. Only a
completed owned projection whose destination is unchanged can be revoked.
Revocation restores the prior file, or removes a leaf originally missing,
without deleting the shared source. A changed projection is refused. A link the user or another tool made is
reported as shared and stays untouched: removing it from the Library is
refused with `notOwnedProjection`.

Backups and receipts live under `.vibebar/agent_library`, with private
directories and `0600` files. Restoration is explicit, revision guarded
and limited to original catalog paths. Backups may contain sensitive
configuration and are never normal inventory data.

## Subagents and slash commands

```swift
let resources = await library.resourceInventory()   // reads, never writes
let hooks = await library.hookInventory()           // read-only, redacted
```

One definition is kept per kind and name in Vibe Bar's own
`.vibebar/agent_library/resources.json` (canonical source; chosen over a new
`~/.agents/` folder because no agent reads one for these resources — every
agent reads only its own folder, so the Library materialises copies there).
Each copy is a single file:

| Kind | Agent | File | Shape |
| --- | --- | --- | --- |
| Subagent | Claude Code | `.claude/agents/<name>.md` | YAML frontmatter `name`, `description`, then the prompt |
| Subagent | Codex | `.codex/agents/<name>.toml` | agent role: `name`, `description`, `developer_instructions` (multiline basic string) |
| Subagent | Grok Build | `.grok/agents/<name>.md` | YAML frontmatter `name`, `description`, then the prompt |
| Command | Claude Code | `.claude/commands/<name>.md` | optional frontmatter `description`, then the prompt |
| Command | Cursor | `.cursor/commands/<name>.md` | the prompt only; Cursor sends the whole file |
| Command | Codex | `.codex/prompts/<name>.md` | listed read-only: Codex no longer reads custom prompts |

Not supported, because the user-level location could not be confirmed on
the installed agent: Cursor subagents (cursor-agent 2026.09.18 loads only a
workspace's `.cursor/agents` and `.claude/agents`), Gemini CLI subagents and
commands (Gemini CLI is not installed to check against), Grok commands (Grok
turns skills into slash commands) and Antigravity (no user-level folder).

**Paths.** `AgentLibraryFiles.isAllowed` accepts the fixed MCP/instruction
catalog unchanged plus one file directly inside a folder above, with that
folder's extension and a name matching `^[a-z0-9](?:[a-z0-9_-]{0,62}[a-z0-9])?$`
— so no `/`, `..`, hidden file, upper case or name over 64 characters.
A resource file that is a link is refused, as is a folder or ancestor that is
a link; nothing is followed. Files are capped at 512 KiB. Inventory lists
each folder's direct `.<ext>` files without recursion (Claude Code's
namespaced sub-folders are not listed).

**Conversion.** Only `name`, `description` and the prompt body move between
agents. Every other key in an adopted file (`model`, `tools`, `effort`,
`argument-hint`, Codex `model_reasoning_effort`…) is kept verbatim as a
native field and written back only into the agent it came from;
`AgentResourceGroup.omittedFields` lists, per agent, what a copy there will
not carry, and Cursor commands drop `description`. A command whose prompt
uses positional words (`$0`, `$1`…) is never moved to another agent: Claude
Code counts from `$0`, Cursor from `$1`. Every render is parsed back and must
equal the definition, or nothing is written (`unsupportedConversion`), which
is how multiline prompts with quote runs, backslashes and control characters
are kept exact in Codex TOML.

**Ownership.** `resource_projections.json` records kind, agent, name and the
SHA-256 of the exact bytes the Library wrote (or of the user's file when it
was adopted). Share creates a missing file, reuses an equal one without
claiming it, updates a file only while its bytes still equal its receipt and
otherwise refuses (`sameNameConflict` for a file the Library never owned,
`projectionModified` for one the user changed). Saving an edit rewrites every
copy still owned and reports the rest. Withdraw and delete remove only owned
copies, withdrawing the receipt first and backing up the file under
`backups/`; `restoreBackup` returns the bytes and withdraws ownership.
Adopt records an agent's existing file as a definition and receipt without
writing the agent's folder. Store and receipt writes are revision-checked
and atomic. A definition's prompt is capped at 256 KiB and its description
at 4,000 bytes, and a save that would make `resources.json` larger than the
4 MiB `readStorage` accepts is refused as `oversizedFile` before anything is
written, so the store can always be read, edited and deleted from.

## Hooks (read-only)

`hookInventory()` reads `.claude/settings.json` (`hooks.<Event>` groups with
a `matcher` and nested `hooks`), `.codex/hooks.json` (the same shape) and
`.cursor/hooks.json` (handlers listed flat per event) through
`AgentLibraryFiles.readOnly`, which is outside every allowlist: no write,
backup or restore reaches these files and nothing listed is run. Each entry
carries event, matcher, handler type, timeout and a summary passed through
`redactHookText` (`VisibleSecretRedactor`, `*KEY|TOKEN|SECRET|PASSWORD*=`
assignments, `--token`-style flags, `SafeLog.sanitize`, 200 characters).
Hooks declared in Codex's `config.toml`, Grok's `~/.grok/hooks/` and
`config.toml`, plugins and managed settings are not listed.

Hooks are not written because sharing one installs a shell command another
agent will run on its own: event names do not map one-to-one (Cursor's
`beforeShellExecution` against `PreToolUse` with a matcher), Codex runs only
hooks the user has trusted, and Claude Code rewrites `settings.json` itself
with no lock convention found in its binary (`.claude.json` has one;
`settings.json` does not), so a per-entry write would need its own
reviewed design.

## Sources and boundaries

Magpie Library was consulted as a design reference for separate resource
types and native formats. Its MIT-licensed implementation was not copied
into this Swift service: [Magpie](https://github.com/yetone/magpie).

Native contracts checked on 2026-09-30:

- [Grok MCP configuration](https://github.com/xai-org/grok-build/blob/main/crates/codegen/xai-grok-pager/docs/user-guide/07-mcp-servers.md):
  user TOML, native header fields, SSE type, name rules and enabled behavior.
  HTTP/SSE encoding was also checked using a synthetic project fixture.
- [Cursor SDK configuration](https://cursor.com/docs/sdk/typescript) and
  [native MCP settings](https://prod.cursor.com/help/customization/mcp):
  URL/header definitions, with SDK transport declarations preserved.
- Antigravity 2.36.0 and the `agy` CLI 1.5.20, checked locally on
  2026-11-30: one `.gemini/config/mcp_config.json` for both, `url` as
  Streamable HTTP with `serverUrl` still accepted, no SSE, and
  `.gemini/GEMINI.md` as the global rules file.
- Subagent, command and hook locations, checked locally on 2026-11-30
  against Claude Code 2.1.332 (binary strings: user `.claude/agents` and
  `.claude/commands`, agent frontmatter schema), Codex CLI 0.172.0 (agent
  role files must define `name`, `description` and `developer_instructions`;
  `hooks.json`), Grok Build's bundled user guide (`~/.grok/agents/*.md`
  with YAML frontmatter) and cursor-agent 2026.09.18 (user `.cursor/commands`
  and `.claude/commands`, workspace-only subagents, `~/.cursor/hooks.json`).
- [Codex global instructions](https://learn.chatgpt.com/docs/agent-configuration/agents-md):
  non-empty override precedence.

No network handshake was performed. `AgentLibraryError` provides stable
internal codes; the UI supplies localized copy. This Core patch changes no
UI hierarchy, Skills behavior, RTK integration or live credentials.
