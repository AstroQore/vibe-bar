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
| Grok Build | `.grok/config.toml`, `mcp_servers` tables | `.grok/AGENTS.md` (also reads `.claude/CLAUDE.md` while `compat.claude.agents` is on) |
| Antigravity | `.gemini/config/mcp_config.json`, `mcpServers` | Reads Gemini CLI's `.gemini/GEMINI.md`, plus `.gemini/config/GEMINI.md` and `.gemini/config/AGENTS.md`, written only as links to the shared file (below) |
| Mistral Vibe | `.vibe/config.toml`, `[[mcp_servers]]` array tables | `.vibe/AGENTS.md` |
| Muse Code | `.config/muse/settings.json`, `mcpServers` | No own user rules file could be confirmed; unsupported |

Antigravity's MCP file is shared by the desktop app and the `agy` CLI. The
legacy `.gemini/antigravity/mcp_config.json` is outside the allowlist: it is
neither read nor written, and a link to it is refused. `.gemini/GEMINI.md`
stays a single Gemini CLI row with a single receipt;
`AgentLibraryTarget.instructionHost` / `instructionReaders` let the UI say
that Antigravity reads it too.

### Antigravity's own rule files

Antigravity also loads `.gemini/AGENTS.md`, `.gemini/config/GEMINI.md` and
`.gemini/config/AGENTS.md`, and de-duplicates locations that are symlinks to
one file (agy changelog: "Fixed global rules being added to the agent's
context more than once when … symlinks to the same file"). Separate regular
files with the same text are *not* de-duplicated, so the Library never
writes a copy. `AgentLibraryTarget.instructionAliasRelativePaths` names the
two `config/` locations; they are in the allowlist and the instruction
link set, are never a row of their own, and are delivered by link only:

| Gemini CLI row (`.gemini/GEMINI.md`) | `config/GEMINI.md`, `config/AGENTS.md` |
| --- | --- |
| Link to the shared file (Vibe Bar's or the user's) | Missing → link to `.agents/AGENTS.md` (only if `.gemini/config/` exists; never created). Regular file with exactly the shared text → backup, then the link. Already leads to the shared file → left. Other text or a link elsewhere → left, `sameNameConflict` for Antigravity. |
| Regular file, missing, or a managed-block destination | Not touched. Edits and managed blocks land in `GEMINI.md` only, so nothing loads twice. |
| Withdrawn, or no longer leading to the shared file | Vibe Bar's links removed (backup restored) while still exactly the receipt's link; a changed one is left (`projectionModified`). |

Every location then resolves to one physical file. Receipts live in
`.vibebar/agent_library/instruction_aliases.json` (path, link text, backup
id), separate from `projections.json`; restoring a location from a backup
revokes its receipt. `linkCanonicalInstructions` delivers them after the
Gemini CLI row, `removeInstructionProjection` withdraws them, and
`reconcileDeliveries()` brings an existing installation (or one where
Antigravity was installed later) in line without sharing again. The
inventory reports them on the Gemini CLI row as `aliases`.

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
unavailable) for the UI. `shareBlockers` itemises every refusal, and
`endpointID` / `endpointLabel`, `differences` and `sameEndpointNames` feed
the identity classification (below).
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

### Minimal writes

Every write to an agent's configuration changes only the entry it means to
change; the file is never re-serialised.

- **JSON** (`AgentLibraryJSONText`, used for every MCP JSON target and the
  three hook files). The editor diffs the value the Library wants against
  the value the file holds and edits the original text: a changed value is
  replaced in place (recursively, so inside an entry the user's key order,
  spacing and the keys the Library does not own stay, and only differing
  values move); a removed member goes with its own line(s) and a comment
  after it on its last line, and the comma before it is tidied; a new
  member is appended after the last one with that member's indentation, the
  file's line ending, indentation step and `:` spacing (one line for a
  file written on one line), and an empty object gets the file's next
  indentation level. A missing path becomes one new member on the nearest
  existing object. Number and string spellings, escapes (a file that keeps
  to ASCII gets `\u` escapes in new strings), a byte-order mark, CRLF
  endings and a missing final newline are kept. A value equal to what the
  file holds writes nothing, and removing a member that was appended gives
  back the original bytes. The result is decoded again and must mean
  exactly the desired document, or nothing is written. Comments are read
  only where the agent reads them — Gemini CLI's `settings.json` (`//` and
  `/* */`; it accepts no trailing comma) — and are an `invalidDocument`
  everywhere else, as before. Foundation's decoder tolerates a trailing
  comma, so such a file still lists, but a write to it is refused
  (`invalidDocument`); so is an edit inside an object that repeats a key
  (`ambiguousDefinition`). Limits: a comment on its own line above a
  removed member stays; an object that becomes empty stays as `{}` (a
  created `mcpServers` is not removed again); an empty object written
  across lines (`{\n}`) comes back as `{}` after one add and remove.
- **TOML** (`AgentLibraryTOML`). A changed value is replaced inside its own
  line: the key as written, its indentation, the spacing around `=` and a
  trailing comment stay. New keys go after the table's last assignment; a
  new server goes after the last MCP table (or at the end of the file) with
  a blank line before it, written the way the agent writes one: bare keys
  where TOML allows, the agent's key order (`name`, `transport`, `command`,
  `args`, `env`, … `url`, `type`, `bearer_token_env_var`, `http_headers`,
  …, as `codex mcp add`, `grok mcp add` and Vibe's model write them), a map
  of plain values as its own `[mcp_servers.<name>.env]` sub-table (Vibe:
  `[mcp_servers.env]` after the element), and Grok's one-element-per-line
  arrays. Removing a table takes its header, its assignments and the blank
  line before it — not comments or tables after it — so adding a server and
  removing it gives back the original bytes. A byte-order mark is kept;
  CRLF is kept when every line break is CRLF; a file without a final
  newline gets none.
- **Only keys the agent needs.** Claude Code gets `type` only for HTTP and
  SSE (it reads an entry without one as stdio), Cursor and Grok only for
  SSE, Muse `transport` only for Streamable HTTP (it reads a missing one as
  stdio), and no target gets an empty `args`; a `type`, `transport` or
  `args` the user's entry already has stays.

The TOML editor does not pretend to be a complete TOML implementation:
ambiguous tables, unsupported MCP inline-table layouts, unsupported
expressions and malformed selected definitions return errors. Other
tables, comments and multiline global instructions remain unchanged.

## Mutations and sharing

Public operations:

- `saveMCPDefinition(target:definition:expectedRevision:replaceExisting:)`
- `deleteMCPDefinition(target:name:expectedRevision:)`
- `shareMCPDefinition(source:name:sourceRevision:targets:)`
- `readMCPDefinitionForEditing(target:name:expectedRevision:)` (native spellings, for the form)
- `readInstruction(id:expectedRevision:)`
- `saveInstruction(id:text:expectedRevision:)`
- `linkCanonicalInstructions(targets:)`
- `removeInstructionProjection(target:expectedRevision:)`
- `reconcileDeliveries()` (called by the host each time a Library page appears;
  changes only what receipts say Vibe Bar owns)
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
refused. Gemini CLI reads a `url` with `type = "http"` as Streamable HTTP and
with `type = "sse"` or no `type` as SSE; any other `type` is unknown and
read-only. An in-place edit keeps a user's `url` + `type` spelling; other
writes emit `httpUrl` for HTTP and `url` for SSE. Antigravity has no `type` field and no SSE: its remote `url` is
Streamable HTTP. The legacy `serverUrl` is read as the same URL (both keys
with different values are ambiguous and read-only), a write always emits
`url` and drops `serverUrl`, and an SSE definition is refused as
`unsupportedTransport` — reported up front in `unsupportedTargets` — rather
than written as HTTP. Grok's confirmed server-name rules apply to new definitions and
sharing; invalid existing rows remain readable and deletable.

### Environment-variable references

A server's headers (remote) and `env` (command) may name environment
variables instead of holding secrets. The Library reads each agent's
spelling into one neutral form, `${NAME}` or `${NAME:-default}`, and writes
it out in the target's spelling (`AgentMCPReferences`); `command`, `args`
and `url` are copied as written. Only names move: no variable's value is
read, written, logged or shown.

| Target | Reads | Written as | Refused |
| --- | --- | --- | --- |
| Claude Code, Grok Build | `${NAME}`, `${NAME:-default}` anywhere in a value | as is | — |
| Gemini CLI | also a bare `$NAME`, read as `${NAME}` | as is | text with a bare `$NAME` it would expand |
| Muse Code | `${NAME}`, `${NAME:-default}`; `$$` is one `$` | `$` before `$` or `{` outside a reference escaped as `$$`, nothing else | a `${` that is not a reference (read-only) |
| Cursor | `${env:NAME}` (a `${NAME}` the user wrote is kept) | `${env:NAME}` anywhere in a value | a default form |
| Codex | `bearer_token_env_var`, `env_http_headers`, `env_vars` (names or `{ name, source = "local" }`) | `Authorization: Bearer ${NAME}` → `bearer_token_env_var`; a header that is one whole `${NAME}` → `env_http_headers`; `NAME: ${NAME}` → `env_vars`; other values to `http_headers` / `env` | embedded or renamed references, defaults |
| Antigravity, Mistral Vibe | nothing (sent as written) | — | any reference |

In the Library's own create/edit form (`saveMCPDefinition`), what the user
types is in the target's own syntax: a reference where the target expands
it (Cursor `${env:NAME}`, `${NAME}`, Gemini CLI `$NAME`, Muse `$$`), text
where it sends values as written; it is written as typed. The form is
filled by `readMCPDefinitionForEditing`, which shows each header and
environment value exactly as the file holds it (Codex's variable-naming
keys as the reference they make), and a value left as shown is recognised
by comparing native text with native text, so nothing is decoded twice and
it keeps what the entry made of it. The cross-agent refusals below
apply only to shares. A refused share fails as `unsupportedReference` (also listed up front in
`unsupportedTargets`); the literal `${…}` is never written. `${…}` text in a
place the target sends as written (Codex `http_headers` / `env`,
Antigravity, Vibe, or Muse's documented `$$` escape) is a literal: the
decoded definition records it in `literalValues`, and literal-ness stays
with the value on every target. It is written unchanged where the target
also sends it as written (Codex `http_headers` / `env`, Antigravity, Vibe),
escaped as `$$` for Muse, and refused (`unsupportedReference`) for Claude
Code, Grok Build, Gemini CLI and Cursor, which would expand it and document
no escape. A literal never becomes a reference and a reference never a
literal; `same()` compares the literal set, so copies made this way match.
(Magpie has no literal notion: it reads any `${NAME}` as a reference.)

Muse's on-disk form and the neutral form are one invertible mapping: on
read `$$` is `$`, `${` must open a reference, any other `$` is itself; on
write exactly the `$` that come before `$` or `{` outside references (all
of them in a literal) are doubled. Decoding an encoded value always gives
the value back, and a value whose meaning is unchanged is written back
byte for byte in the user's own spelling. `reconcileDeliveries()` only
looks at literals in agents that send them as written (Codex, Antigravity,
Vibe), and treats a receipt-owned copy as stale only when its header and
environment text equal the source's own text (an earlier version's
verbatim copy): it is then compared with the source read in its own syntax
and written for the target, or reported when the target cannot carry it. A Codex entry with both a written-out
`Authorization` and `bearer_token_env_var`, a header named in both places,
or an `env_vars` source other than `local` is read-only (`unknown`).
Writes keep the target's own spelling wherever the neutral meaning is
unchanged (a Cursor `${NAME}`, Codex `env_vars` tables), so sharing
Claude → Cursor → Claude returns the original bytes and a second share is
a no-op. `reconcileDeliveries()` re-shares, converted, a copy an earlier
version wrote verbatim where the MCP receipt still owns it, and reports
every other entry holding such a literal (`unsupportedReference`, with the
server name) without touching it.

Mistral Vibe 3.1.4 (`vibe/core/config/models.py`) keeps a list of servers:
each `[[mcp_servers]]` element has `name`, a required `transport`
(`stdio`, `http` or `streamable-http` — both HTTP spellings use the same
Streamable HTTP client, so a write keeps the user's spelling and new ones
say `streamable-http`; there is no SSE), `command` (a string Vibe splits with
shell rules), `args`, `env`, `url`, legacy top-level `headers` or an
`[mcp_servers.auth]` block, and Vibe-only fields (`startup_timeout_sec`,
`tool_timeout_sec`, `disabled`, `prompt`…). The TOML editor's array-table
mode keys elements by their `name`, attaches `[mcp_servers.<key>]` sub-tables
to the element above them, edits only the named element's lines, appends a
new element at the end and removes an element with its sub-tables. A plain
`[mcp_servers.<name>]` table, `[mcp_servers]`, a nested array or a nameless
or repeated name makes the file read-only (`unsupportedTOML` /
`ambiguousDefinition`). Only a command made of shell-safe characters moves
between Vibe and another agent (`unsupportedConversion` otherwise), a name
must already be Vibe's normal form (`normalize_mcp_server_name`), and
`headers` beside an `auth` block is refused. Vibe rewrites `config.toml`
whole under an exclusive `flock` on
`.vibe/locks/config/<first 32 hex of SHA-256(resolved path)>.lock`;
`VibeConfigLock` takes the same lock (5 s, then `targetBusy`) when that
folder exists, creating the lock file as Vibe does, and takes none when it
does not.

Muse Code 1.4.25 (`muse mcp add --user` writes `mcpServers` in
`~/.config/muse/settings.json`; the binary's `McpServerSettings` has
`enabled`, `mode`, `transport` = `stdio` | `streamable_http`, `command`,
`args`, `env`, `framing`, `url`, `headers`). A missing `transport` reads as
stdio, so a write adds `transport` only for Streamable HTTP (and keeps one
the entry already has); SSE is refused. Muse-only
fields stay with Muse. Muse keeps a `.settings.json.lock` beside the file,
but its locking protocol could not be confirmed, so no lock is taken: a
Muse write is the usual re-read, revision check and atomic rename, and a
save Muse makes in the same instant can still be lost (it is backed up).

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

### Header helpers

A remote server may name a *header helper*: a command the agent runs to get
request headers. Three agents have one with the same contract — run through
`sh -c`, standard output one JSON object of string header names and values,
at most 10 seconds, a helper header replacing a static one of that name —
and the definition reads all three into one neutral `headersHelper` field:

| Agent | Key | Transports | Variables it sets | `${VAR}` in the command |
| --- | --- | --- | --- | --- |
| Codex 0.172.0 | `http_headers_helper` (non-empty string) | Streamable HTTP | none found | left to the shell |
| Claude Code 2.1.332 | `headersHelper` | `http`, `sse` | `CLAUDE_CODE_MCP_SERVER_NAME`, `_URL` | expanded first |
| Grok Build 1.0.92 | `headers_helper` | HTTP, SSE | `GROK_MCP_SERVER_*`, `CLAUDE_CODE_MCP_SERVER_*` | expanded first |

Cursor, Gemini CLI, Antigravity, Mistral Vibe and Muse Code have none (Muse's
bundled import guide lists both spellings as unsupported). A share converts
the key and nothing else: an unchanged command keeps its bytes, the round
trip Codex → Claude → Codex is a no-op, and `same()` compares the neutral
field, so `{url, http_headers_helper}` and `{type, url, headersHelper}` with
one URL and command are one definition in sync — unless the same text runs
differently in the two agents (`${…}` expanded by only one, or a variable
only one sets), which is a different setting (`.headerHelper`, `.kind`). A share is refused — never
written without the helper, never emulated by resolving its output — when
the target has no helper, when the command holds `${…}` and only one side
expands it, or when it names a variable only the source sets. A helper on a
command server or a blank one makes the entry read-only (`unknown`). The
command is shown and moved as written; Vibe Bar never runs it.

Checked locally on 2026-12-01: `codex mcp get --json` against a throwaway
`CODEX_HOME` (string accepted; array, table, empty and stdio refused),
Codex and Claude Code binary strings, Grok's bundled user guide ("Headers
from a command"), the cursor-agent bundle, agy and the Antigravity app, the
Mistral Vibe package and Muse's bundled import guide. Magpie keeps
`http_headers_helper` as a Codex-only key and does not convert it.

### Identity: endpoint first, then settings

`AgentMCPEndpoint.of` fingerprints a definition independent of its name. A
remote server is its URL with scheme and host case-folded, the default port,
trailing slashes, an empty query, user info and fragment dropped, path case
kept. A command server is its program's file name plus what it starts: the
package after `npx`/`bunx`/`pnpx` (`-y`, version pins dropped), `uvx` (with
`--from`), `pipx run`, the script after `node`, the module after
`python -m`, the image after `docker run`; any other program is its file
name, its arguments being settings. Shells, generic launchers, unknown
runner options that may take a value, or a `$` reference make the endpoint
unknown, and an unknown endpoint matches nothing. The label shown is the
host or command and package, redacted; the normalised key is only digested.

Rows of one name are split by endpoint (`AgentMCPGroup.identity`):

- same endpoint, `same()` → in sync;
- same endpoint, settings differ → `differentSettings`, with
  `differences[target]` naming transport, URL or command, arguments,
  authentication method (helper, written-out or referenced `Authorization`,
  agent sign-in keys, none), helper, each header (case-folded) and
  environment variable by presence, value or literal-vs-reference, timeouts,
  on/off and other agent keys — values compared, never carried;
- another endpoint (or an unknown one that is not equal) → `isNameClash`:
  one group per endpoint, the other agents' circles `unavailable`
  (`sameNameConflict`, which takes precedence over any share blocker), never
  an overwrite; `renameMCPDefinition` renames one agent's entry in a single
  write. Inside each such group `identity` is still single, in sync or
  different settings, and alignment within the group stays available;
- another name, same endpoint → `sameServerNames`, a hint; nothing is merged.

"Use this agent's version everywhere" is `planMCPAlignment` → shown →
`applyMCPAlignment`: per agent with the same name and endpoint, the changes
the write makes (from the converted entry it would write), or the blockers
that refuse it. It replaces: settings only the target holds (an
`enabled = false`, a timeout, another agent key) are removed, the target's
own spellings of converted settings are kept, and the preview lists exactly
that. Apply plans again and refuses the whole plan
(`confirmationMismatch`) unless nothing changed; each write backs up first
and records a receipt as a share does. An equal copy is left unchanged; one
whose endpoint differs or is unknown is never written.

### Share blockers

`AgentMCPShareBlocker` names the setting (server name, transport, helper,
a header or environment variable by name, an agent key by name, `enabled`,
Vibe's command line), the reason (`targetLacksFeature`,
`targetDoesNotExpand`, `targetWouldExpand`, `referenceShapeUnsupported`,
`helperExpansionDiffers`, `helperContextDiffers`, `unknownSetting`,
`nameRules`, `unreadable`, `shellCommand`, `conflictingAuth`, `other`), the
source and target agents, the error code, and `affectsAuthentication` —
sharing without such a setting is never offered. The inventory carries them
per target (`shareBlockers`, the same keys as `unsupportedTargets`) and a
refused share returns them on its `AgentLibraryProblem`. No value is part of
a blocker. Vibe Bar has no agent-facing (MCP tool) Library inventory.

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

## Hooks

```swift
let found = await library.hookInventory()            // every entry, redacted
let hooks = await library.hookLibraryInventory()     // the Library's own
let plan = try await library.planHookShare(id: "hook:notify", targets: [.claude, .codex])
let result = try await library.applyHookPlan(plan)   // only after the user confirmed `plan`
```

`hookInventory()` lists every entry in `.claude/settings.json`
(`hooks.<Event>` groups with a `matcher` and nested `hooks`),
`.codex/hooks.json` (the same shape) and `.cursor/hooks.json` (handlers flat
per event, a numeric `version`), read through `AgentLibraryFiles.readOnly`.
Each entry carries event, matcher, handler type, timeout and a summary
passed through `redactHookText` (`VisibleSecretRedactor`,
`*KEY|TOKEN|SECRET|PASSWORD*=` assignments, `--token`-style flags,
`SafeLog.sanitize`, 200 characters). Hooks declared in Codex's
`config.toml`, Grok's `~/.grok/hooks/` and `config.toml`, plugins and
managed settings are not listed.

**Definitions** (`hooks.json` in the Library store) hold a name
(`validName`), an event, an optional matcher, the command (at most 16 KiB,
no control characters other than tab and newline) and an optional timeout
(1–86 400 s). A portable event takes no matcher, since each agent names its
tools differently; an agent's own event (`claude:PermissionRequest`) is
shared with that agent only, must be one it runs, and keeps its matcher
verbatim.

| Portable | Claude Code | Codex | Cursor |
| --- | --- | --- | --- |
| `turn-end` | `Stop` | `Stop` | `stop` |
| `before-tool` | `PreToolUse` | `PreToolUse` | `preToolUse` |
| `after-tool` | `PostToolUse` | `PostToolUse` | `postToolUse` |
| `prompt` | `UserPromptSubmit` | `UserPromptSubmit` | `beforeSubmitPrompt` |
| `session-start` | `SessionStart` | `SessionStart` | `sessionStart` |

Claude Code and Codex get `{"hooks": [{"type": "command", "command", "timeout"?}],
"matcher"?}` appended to the event's list; Cursor gets
`{"command", "timeout"?, "matcher"?}` (seconds — cursor-agent multiplies by
1000), and a new Cursor file starts as `{"version": 1, "hooks": {…}}`. A
Cursor file without a numeric `version` is already rejected by Cursor and is
not repaired (`invalidDocument`). The hook files are edited like the MCP JSON
targets (minimal writes, above): only the Library's entry is added,
replaced or removed in the user's text, and withdrawing a share gives back
the file's original bytes. Grok
Build (`[[hooks.<Event>]]` tables in `config.toml`), Gemini CLI (not
installed) and Antigravity (`hooks.json` named hooks) could not be checked
against an installed copy and receive none.

**Confirmation.** Saving a definition writes no agent file. A share or
withdrawal is planned first; an `AgentHookPlanItem` carries the agent, the
absolute path, the action (`add`, `update`, `remove`, `unchanged`,
`reuse`), the native event, matcher, raw command, timeout, the file
revision, `alsoRunBy` (cursor-agent also runs Claude Code's user hooks,
skipping one whose event and command it already has) and
`needsCodexReview`. `applyHookPlan` plans again from the current files and
store and refuses the whole plan with `confirmationMismatch` unless the
digest is identical, so what is written is exactly what was shown. There is
no remembered approval.

**Ownership.** `hook_projections.json` records agent, name, native event and
the SHA-256 of the entry object as written. An entry is found by that
fingerprint, never by position. A user entry equal to the definition is
reused without being claimed; an entry no longer equal to its receipt is the
user's (`projectionModified`) and is neither updated nor removed: withdrawing
it plans a `release`, which drops only the receipt and leaves the file as it
is, after which the definition can be deleted. A target that still holds a
Library copy stays withdrawable when an edited definition can no longer go
there (for example a portable hook changed to another agent's own event). Updates
replace the owned entry in place (moving it when the event changed);
removal deletes only it, dropping an event list left empty. Every write
withdraws the old receipt first, backs up the file and publishes the new
receipt only afterwards; a whole-file `restoreBackup` withdraws every hook
receipt for that agent. A definition is deleted only once no agent holds a
Library copy (`stillShared`).

**Codex trust.** Codex 0.172.0 runs a `hooks.json` hook only after the user
trusts it: trust lives in `config.toml` as
`[hooks.state."<hooks.json path>:<snake_event>:<group>:<handler>"]` with a
`trusted_hash`, and at start Codex asks "Hooks need review" for new or
changed hooks. The Library never writes that table. It reads only its table
headers: an owned entry with no record at its position is `awaitingReview`
("written, waiting for your approval in Codex"), one with a record is
`reviewRecorded` — Codex still compares the hash, which Vibe Bar cannot
check. Removing an entry from the middle of a list shifts the positions of
later ones, so Codex asks for those again (it fails closed).

**Claude Code's settings lock.** Claude Code 2.1.332 saves user settings
through `updateSettingsForSource` under proper-lockfile on
`<settings.json path>.lock` (`realpath: false`, stale after 10 s), waiting up
to 500 ms and then writing without the lock ("no lock on … writing without
it"). `ClaudeConfigLock` takes the same lock around every
`.claude/settings.json` write and restore, so the re-read, revision check and
rename cannot interleave with a save that honours it; the residual risk is a
Claude Code save that gives up waiting while the Library holds the lock for
longer than 500 ms, which the short critical section is designed to avoid.

## Managed blocks

```swift
try await library.upsertManagedBlock(file: .agent(.claude), id: "memory", content: text, expectedRevision: rev)
try await library.removeManagedBlock(file: .agent(.claude), id: "memory", expectedRevision: rev)
```

A block is the lines between `<!-- vibebar:begin <id> -->` and
`<!-- vibebar:end <id> -->`, each alone on its line, with an id matching
`^[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?$`, in any instruction target
(`AgentInstructionFile.canonical` or an agent's own file). A content line
that looks like a marker — `<!--`, optional spaces and backslashes, then
`vibebar:` in any case — gets one more backslash before `vibebar:` and loses
it on read, so content can never open, close or fake a block. A file with
any broken marker (a near-miss spelling, upper-case id, duplicate, unmatched
or nested pair) has no blocks: every write is refused with `corruptMarkers`
and the inventory flags it.

Insert appends after one blank line (only when the last line is not
already blank; the receipt records whether it added one) and ends the file
with a newline;
update replaces only the lines between the markers; remove drops both
markers and the blank line insert added, restoring the original bytes
(including a missing final newline, recorded in the receipt). The file's
line ending (CRLF or LF) is kept and content is normalised to it. A missing
file is created; removing the only block leaves an empty file.
`managed_blocks.json` records the resolved file, the id and the SHA-256 of
the escaped body. A block without a receipt is someone else's
(`sameNameConflict`); one whose body changed is the user's
(`projectionModified`). An agent file that links to the shared source is
written through — the block lands in the shared file, `affectedTargets`
names every agent reading it (link readers, `instructionReaders`,
compatibility readers) — and the link is never replaced. A whole-file
instruction restore withdraws that file's block receipts. These calls never
touch `.claude.json`, so Claude's config lock is not involved. Saving one
block across several rows treats rows that resolve to the same file as one
destination (`AgentManagedBlockChange.plan`): it keeps the block while any of
them is selected.

## What agents load on their own

`agentProvidedInventory()` lists skills and MCP servers an agent loads
itself, never written, shared, edited or adopted. `AgentProvidedItem` has no
revision or operation token; its fields are kind, agent, name, description
(skills), origin (`builtIn` or `plugin(<install name>)`), transport
(servers), path and the plugin's on/off state when the agent records one.
Server entries are reduced to the keys that decide the transport before
anything else happens; URLs, commands, headers, env and tokens are not
kept.

| Agent | Install record | Plugin layout |
| --- | --- | --- |
| Claude Code | `.claude/plugins/installed_plugins.json` v2, user-scope `installPath` inside `.claude/plugins/`; `enabledPlugins` in `.claude/settings.json` | `.claude-plugin/plugin.json` (`skills`), `skills/<name>/SKILL.md`, `.mcp.json` or manifest `mcpServers` |
| Codex | `[plugins."<name>@<marketplace>"]` in `.codex/config.toml` (`enabled`) | newest of `.codex/plugins/cache/<marketplace>/<name>/<version>/`, `.codex-plugin/plugin.json` `skills` / `mcpServers` paths |
| Antigravity | folders under `.gemini/config/plugins/`, `.gemini/antigravity/builtin/plugins/`, `.gemini/antigravity-cli/builtin/plugins/` | `plugin.json`, `skills/<name>/SKILL.md`, `mcp_config.json` (`mcpServers`) |

Antigravity's bundled skills (`.gemini/antigravity/builtin/skills`,
`.gemini/antigravity-cli/builtin/skills`) are listed with origin `builtIn`
and are also the Skills page's built-in rows. Paths an agent recorded
outside its own plugin folder, links and `..` are ignored; reads go through
`readOnly` / `readOnlyDirectory`, which refuse linked ancestors. None of
these files is in any allowlist. Not listed: Muse Code's bundled skills
(several variant folders per bundle whose active one could not be
confirmed), Cursor extensions (no skill or MCP declaration found in the
installed extensions), Grok and Vibe plugins (not checked).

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
  `.gemini/GEMINI.md` as the global rules file; the bundled changelog lists
  `.gemini/AGENTS.md` and both `.gemini/config/` counterparts and the
  symlink de-duplication.
- Environment references, checked locally on 2026-11-30: codex-cli 0.172.0
  (`mcp add --help`: `--bearer-token-env-var`; binary: `env_http_headers`,
  `env_vars` with `source`), cursor-agent 2026.09.18 (bundle: `${env:NAME}`,
  also `${NAME}` / `${NAME:-default}`), Grok Build's user guide
  (`${VAR}`, `${VAR:-default}` in `url`, `command`, `args`, `env`,
  `headers`), Muse Code 1.4.25 (bundled import guide: `${VAR}`,
  `${VAR:-default}` in `env` and headers), Mistral Vibe 3.1.4 (no expansion;
  `api_key_env` unused here). Gemini CLI's expansion and Antigravity's lack
  of it are taken from Magpie's notes (Gemini CLI 0.62.0 settings loader;
  agy 1.2.16), not run here. Magpie's `internal/library/envref.go` is the
  reference design for this conversion.
- Subagent, command and hook locations, checked locally on 2026-11-30
  against Claude Code 2.1.332 (binary strings: user `.claude/agents` and
  `.claude/commands`, agent frontmatter schema), Codex CLI 0.172.0 (agent
  role files must define `name`, `description` and `developer_instructions`;
  `hooks.json`), Grok Build's bundled user guide (`~/.grok/agents/*.md`
  with YAML frontmatter) and cursor-agent 2026.09.18 (user `.cursor/commands`
  and `.claude/commands`, workspace-only subagents, `~/.cursor/hooks.json`).
- [Codex global instructions](https://learn.chatgpt.com/docs/agent-configuration/agents-md):
  non-empty override precedence.
- Hooks, blocks, agent-provided content and the Vibe / Muse / Grok targets,
  checked locally on 2026-11-30 against Claude Code 2.1.332 (binary: hook
  events, the settings lock, plugin records), Codex CLI 0.172.0 (binary:
  hook events and trust table; plugin cache layout), cursor-agent 2026.09.18
  (bundle: hook steps, Claude event mapping, `version` validation, Claude
  user hooks with command de-duplication), Mistral Vibe 3.1.4 (installed
  Python package: MCP models, config lock, `$VIBE_HOME/AGENTS.md`), Muse
  Code 1.4.25 (`muse mcp --help`, binary settings fields), Grok Build 1.0.92
  (bundled user guide: `~/.grok/AGENTS.md`, `compat.claude.agents`) and
  Antigravity's bundled plugin skill.

- Minimal writes, checked locally on 2026-11-30: `codex mcp add` (0.172.0)
  and `grok mcp add` run against a throwaway home show the table shape the
  TOML editor copies (bare keys; `command`, `args`, then an `env` /
  `headers` sub-table; Grok's one-element-per-line arrays); `muse mcp add
  --help` and Muse's bundled guide (`transport` defaults to `stdio`) for
  Muse's optional `transport`. Magpie's `internal/edit` (`SetJSON` /
  `DelJSON` over gjson offsets on a comment-blanked copy, `SetTOMLTable`)
  was read as the reference for editing text in place; its code was not
  copied. Unlike it, the Library appends a new member after the last one
  rather than first, patches inside a changed entry instead of re-marshalling
  the whole value, and keeps a server's TOML table instead of replacing it.

No network handshake was performed. `AgentLibraryError` provides stable
internal codes; the UI supplies localized copy. This Core patch changes no
UI hierarchy, Skills behavior, RTK integration or live credentials.
