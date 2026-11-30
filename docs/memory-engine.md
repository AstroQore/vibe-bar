# Memory engine

Vibe Bar can serve one Obsidian vault as the shared long-term memory of every
agent on this Mac. The vault holds the data, as plain Markdown the user reads
and edits in Obsidian. Vibe Bar holds the engine: indexing, retrieval, the
write pipeline, lifecycle, and the MCP tools. Agents use the tools; they do not
read or write vault files themselves.

This document is the contract between the engine, its MCP tools, and any tool
that prepares a vault for it. It is normative for the vault format ("format 2").

## 1. Principles

1. **One door.** Agents reach memory only through `memory.*` MCP tools. The
   engine guarantees format, links, timestamps and de-duplication, so no agent
   has to follow a written protocol and no linter has to catch what one missed.
2. **The vault is the truth, the index is a cache.** Everything under
   `~/.vibebar/memory/` can be deleted and rebuilt from the vault.
3. **The user's edits win.** A note changed in Obsidian is re-read as it is.
   The engine rewrites a note only through an explicit tool call, and never a
   region it does not own.
4. **Nothing is deleted.** Forgetting archives. Correcting supersedes.
5. **Select, do not generate.** Where a model helps, it classifies, ranks or
   verifies. It never rewrites a fact. Generated text is confined to marked
   summary blocks and is checked against the notes it summarises.
6. **Off until bound.** The feature does nothing until the user picks a vault,
   and the choice is limited to vaults Obsidian itself has registered.

## 2. Binding a vault

- Candidates come from Obsidian's registry
  (`~/Library/Application Support/obsidian/obsidian.json`, key `vaults`:
  id → `{path, ts, open?}`). An arbitrary folder cannot be chosen.
- The binding stores the vault id and path in `AppSettings`. If the path
  disappears or the id leaves the registry, the engine pauses and says so.
- A vault is usable when `_system/memory.json` exists with `"format": 2`.
  A vault without it is offered **initialise** (empty vault: writes the file
  and the folders in § 3) or is reported as needing migration (it has notes in
  another shape; migration is a separate, explicit tool and not part of the
  app).
- Never touched: `.obsidian/`, `.git/`, `.trash/`, any dot-folder.

`_system/memory.json`:

```json
{
  "format": 2,
  "restricted": ["company"],
  "cold": ["archive"],
  "timezone": "Asia/Shanghai",
  "brief": {"maxChars": 4000}
}
```

`restricted` folders are **segregated domains** (§ 7): searched like any other
note and labelled with their domain, but never cross-referenced by the engine.
(The key keeps its name for format compatibility.) `cold` folders are indexed
lazily and searched only when a call sets `includeCold`; `memory.read` opens
a cold note by id. They are never rewritten and never reviewed: a cold note
appears in no `memory.review` bucket or count, and takes part in none of its
comparisons (shared basenames, repeated titles).

## 3. Vault layout

```
_system/memory.json      format marker and vault-level settings
_system/BRIEF.md         generated daily brief (fallback when MCP is absent)
hubs/<slug>.md           one hub per entity: project, host, service, harness, person
notes/<yyyy>/<file>.md   atomic notes, any kind
user/preferences.md      a hub like any other, kind: hub, entity: user
company/…                segregated domain; same shapes inside
company/_BRIEF.md        the domain's own generated brief
archive/…                cold; never rewritten by the engine
```

- Basenames are unique vault-wide, so `[[basename]]` always resolves.
- A new atomic note is named `<yyyy-mm-dd>-<kebab-title>-<4 hex>.md`. The
  suffix makes two devices creating a note in the same minute collision-free.
- Existing folders outside this list are left alone and indexed as notes.

## 4. Note format

YAML front matter followed by Markdown. Unknown keys are preserved. The
front matter opens with `---` on the first line and closes at the first later
`---` or `...` line; both delimiters start in column 0, so an indented `---`
(inside a block scalar, say) is content. A key the engine changes rewrites
only that key's lines; every other byte stays as it was.

| Key | Required | Values |
| --- | --- | --- |
| `id` | yes | 26-char ULID, assigned once, never reused |
| `kind` | yes | `hub`, `fact`, `decision`, `incident`, `runbook`, `preference`, `capability`, `workstream`, `reference` |
| `title` | yes | one line |
| `status` | yes | `active`, `candidate`, `superseded`, `archived`. A missing or unrecognised value is read as `active` (the note is the user's) and reported as non-conforming. |
| `scope` | yes | `global`, or `project:<slug>`, `host:<slug>`, `service:<slug>`, `harness:<slug>`, `company` (see below) |
| `entities` | no | list of quoted wikilinks to hubs, e.g. `["[[vibe-bar]]"]` |
| `origin` | yes | `user`, `agent`, `distilled`, `imported` |
| `author` | yes | free-form caller identity (the MCP client name), not an enum |
| `created`, `updated` | yes | ISO 8601 with offset |
| `verified` | no | date the content was last checked against reality |
| `volatility` | yes | `stable`, `slow`, `volatile` |
| `confidence` | yes | `high`, `medium`, `low` |
| `source` | yes | `verified`, `user-stated`, `inferred`, `unverified` |
| `supersedes`, `superseded_by` | no | note handles: the id, or the basename of a note without one; resolved by id first, then by basename |
| `archived_reason` | no | why the note was archived; written by `memory.forget` from its `why` |
| `merged_into` | no | on an archived note, the handle of the current note its content now lives in (`memory.forget` with `mergedInto`). Distinct from `superseded_by`: the note was retired as redundant, not replaced as wrong, and the supersede chain is left alone |
| `contradicts` | no | note handles, as above; set by `memory.save` on a candidate that contradicts them (§ 9) |
| `evidence` | no | list of strings: session refs, commands, paths, URLs |
| `pinned` | no | boolean |
| `tags` | no | list |

A note's segregated domain (§ 7) comes from its folder, never from its
`scope`. The one domain word `scope` accepts is the literal `company`,
whatever `restricted` lists: a `scope` naming another configured domain is
reported as an invalid value, and `company` is accepted even in a vault that
does not list `company`. A note the engine saves into a domain without a
`project:`/`host:`/`service:`/`harness:` scope gets `scope: company` when
the domain is the folder `company`, otherwise `scope: global`. As a
`memory.save` argument, `scope` must instead name a configured domain or be
a scope other than `company`.

Rules the engine enforces on its own writes and reports (never "fixes") on
notes it did not write:

- An atomic note states one thing. Soft size target 4,000 characters; the
  engine warns above 12,000 and suggests a split. There is no hard cap.
- A note with a `project:`/`host:`/`service:`/`harness:` scope links its hub
  in `entities`.
- `status: superseded` carries `superseded_by`.

### Hubs

A hub is the entry point for one entity. A note counts as a hub when its
`kind` is `hub` or when it sits in a folder named `hubs` at any depth
(`hubs/x.md`, `projects/hubs/x.md`); every such note is listed as a hub and
used as a project's entry point. The engine writes a hub's marked block only
at `hubs/<file>.md`, `<domain>/hubs/<file>.md` or `user/preferences.md`; a
hub anywhere else is read, never rewritten (if it carries the markers, the
daily pass counts its block as a failed write and retries it). It has two
parts:

```markdown
<!-- vibebar:begin state -->
…generated "current state" summary and the list of open workstreams…
<!-- vibebar:end -->

Anything outside the markers belongs to the user and is never rewritten.
```

Only markers outside fenced code and inline code spans count: a hub that
shows the markers in a code example keeps that example as it is, and the
block is the first pair after it.

`memory.save` with `kind: "hub"` creates a hub: `hubs/<slug>.md`, or
`<domain>/hubs/<slug>.md` when the call's `scope` or `cwd` attributes it to a
domain (§ 7), where `<slug>` is the call's `project` in kebab case. The file
has the format 2 keys (`kind: hub`, `status: active`, `scope:
project:<slug>`, `entities: ["[[<slug>]]"]`), an H1 with the title (the
call's `title`, else its `project`), `text` as the lead paragraph, then the
marked block with an empty list, and `why` under `## Why`. It is created
exclusively and never replaces a file; any existing note with that basename,
in any folder (cold and `_system/` included, dot-folders excepted), refuses
the call, and so does a link into another domain in `text`, `title`, `why`,
`evidence` or `project` (§ 7). Basenames compare case-insensitively, as links resolve, and the
check looks at the files on disk as well as the index, so a file synced in
since the last scan counts.

`memory.save` with `kind: "hub"` and `replaceLead: true` instead replaces the
**lead paragraph** of the existing hub named by `project`: the lines strictly
between its H1 and the line that opens its marked block. It is a separate flag
rather than the meaning of a repeated hub save, so an agent that means to
create a hub never rewrites an existing one by accident. Only a hub directly
under `hubs/` or `<domain>/hubs/` qualifies (write target `hubLead`), and only
when it is `active`, its first heading is the H1, no heading sits between the
H1 and the block, and the opening marker starts its line; otherwise the call
is refused and the lead stays for Obsidian. A lead is a short paragraph:
`text` and `why` may contain no heading, no marker text and no code-fence line
(``` or ~~~; inline code is fine); secrets are refused, and a link into another
domain is refused as for any save (§ 7), checked on the text as it will be
written (the lead and the History annotation). After composing, the H1, lead
and state block must still be found where they were, or nothing is written. The previous lead is appended to a closing
`## History` section (created when the last `##` section is not already
`History`), as `### Lead until <day>`, the old text verbatim, and a line
naming the caller and its `why`, so nothing is lost and the history reads in
Obsidian. The front matter gains only a new `updated`; `title`, `evidence` and
`source` of the call are not used. A lead that already reads exactly so
answers `already-known` and writes nothing. The answer action is `updated`.

The marked block is the only generated prose in the vault. Each sentence in it
carries the id of the note that supports it; a sentence the verifier cannot
tie to a note is dropped before the block is written.

## 5. Index and sidecar

`~/.vibebar/memory/<vault id>/`:

- `index.sqlite3` — notes, front matter, chunks (split on headings, then on
  paragraphs to a target of ~1,200 characters), an FTS5 trigram table over
  chunk text and titles, the link graph, and optional chunk embeddings.
- `usage.sqlite3` — per-note hit count and last hit time, per device.
  Usage is never written into a note.
- `state.json` — last brief time, last full scan, pending write journal.

A rebuild swaps the index through a placeholder database in the same
directory (`index-swap-*`), never the system temp folder; a placeholder left
by an interrupted swap is removed when the engine opens.

The vault is watched with FSEvents. A changed file is re-parsed and re-chunked
when its size or mtime moves; a full reconciliation runs at bind and daily.
Indexing runs off the main thread and yields under battery or thermal
pressure, like the session index.

## 6. Retrieval

A query runs up to four stages; each later stage is optional and degrades to
the one before it.

1. **Lexical** — FTS5 trigram over chunks and titles (substring match, CJK
   safe); queries under three characters fall back to title and tag match.
2. **Semantic** — cosine over chunk embeddings when an embedding provider is
   configured. Fused with lexical by reciprocal rank.
3. **Graph** — the hubs linked from the top results, and for a `cwd` the hub
   of the project that directory belongs to, are added as candidates.
4. **Judge** — when a decision model is configured, candidates are scored for
   relevance to the query and task in one batched call; candidates under the
   threshold are dropped.

The call's filters — status, `scope`, `kind`, `project`, folder class —
decide which hits are eligible before any candidate cap is applied, so a run
of archived or out-of-scope hits never hides an eligible one ranked after
them (status and `kind` filter in SQL; the rest page through the lexical
ranking, at most 50 pages of hits per call). `archived` notes are never returned; `superseded` ones are left out of
`memory.search` and `memory.context` (the replacement is what is current;
`memory.read` still opens the old note by id, and the Workbench lists it
flagged).

Ranking then applies: `pinned` up, `status: candidate` down, `volatile` notes
whose `verified` is older than 30 days down and flagged. Results are trimmed
to the caller's character budget, never mid-chunk.

`memory.context` with a `cwd` that maps to a project hub always shows that
hub's state block: a block longer than the section's share (a quarter of
`maxChars`) is cut at a line with a pointer to the hub rather than left out.
In its task section, notes of that project (the hub, a note scoped to it, or
one linking it in `entities`) are scored up (×2), and notes or hubs of other
projects down (×0.5), so a lexical hit in another project's title — a task
that says "bug" meeting a hub called "Debug Agent", since trigram matching is
substring matching — never outranks the cwd's own project.

Every result line carries a trust tag the agent can act on:
`[verified 2026-11-20]`, `[unverified]`, `[volatile · verified 2026-09-01 ·
re-check before relying on it]`.

## 7. Segregated domains

The folders listed under `restricted` (default `company`) are segregated
domains. The one rule is that the engine does not cross-reference them.

- **Retrieval.** Notes in a domain take part in `memory.search`,
  `memory.context` and `memory.read` and rank like any other note, but every
  result's trust tag names the domain (`[company · verified 2026-11-20]`). A
  call may pass `scope: "company"` to search only that domain or
  `scope: "-company"` to leave it out. `memory.context` prefers the domain of
  the project `cwd` maps to; otherwise a domain note enters the brief only when
  it ranks among the top results for `task`, always with its tag.
- **No cross-references the engine makes.** A new note in a domain links only
  hubs of that domain; a note outside never gains a `[[link]]`, `entities` or
  `supersedes` pointing into one. Finding neighbours and relating (§ 9) happen
  inside one domain, so content is never merged across the boundary, and
  `supersede` never crosses it. A hub's state block lists only notes of its own
  domain (outside every domain, or inside the same one).
- **Attribution.** A note's domain comes from the caller's `scope`; without
  one, a `cwd` inside a domain's project puts it there, otherwise it is written
  outside. A decision model may be asked whether content concerns a domain;
  an uncertain answer falls back to the caller's or the `cwd`'s attribution.
- `_system/BRIEF.md` never carries domain content — every agent reads it. Each
  domain gets its own `<domain>/_BRIEF.md`, built the same way from that domain
  only.
- **Links a caller writes.** The same boundary holds for links in the text
  an agent sends: content inside a domain is not linked from outside it, and
  one domain does not link another. A note may link notes outside every
  domain and notes of its own domain. `memory.save`, `memory.supersede` and
  `memory.verify` look at every `[[link]]`, `![[embed]]` and Markdown link to
  a vault path in `text`, `why` and `evidence` (code is not a link); a link
  points into a domain when its path starts with that domain's folder
  (`[[company/hubs/acme]]`), or, without a folder, when its basename matches
  only notes of that domain. A path is normalised first: every `.` and `..`
  is resolved, from the vault root for a wikilink or a `/` path, and from the
  linking note's folder for any other Markdown link; both readings are
  checked, and a link that climbs above the vault root is refused.
  Reference-style links count too: every definition line
  (`[ref]: company/x.md`, also inside a blockquote) is checked, since every
  `[text][ref]`, `[ref][]` or `[ref]` use resolves through one. Evidence a
  `memory.save` merges into an existing note (same fact) is checked from that
  note's folder, where it lands, not from where a new note would go. Such a
  call is refused with the link named and nothing written — the text is
  never rewritten. A link that matches no note is kept.
- **Review.** `memory.review` compares notes only within one domain (or
  among notes outside every domain): a shared basename, a repeated title
  across project scopes and a `contradicts` title never name a note of
  another domain. An interrupted write is listed only to a call whose
  `scope` admits its folder's domain.
- `memory.context` resolves `cwd` to an active project hub only: an
  archived or superseded hub is not the project's entry point. (Domain
  attribution on save still counts a retired hub, so a domain project's new
  notes stay in the domain.)
- Cross-domain links the user writes in Obsidian are indexed and shown as they
  are; the engine neither removes nor reports them.

## 8. MCP tools

All tools answer compact text by default (`format: "json"` available). Read
tools are always on once a vault is bound. Write tools are behind one setting,
on by default; a vault is only ever bound by the user.

| Tool | Does |
| --- | --- |
| `memory.context` | `{cwd?, task?, maxChars?}` → one brief for the start of a task: the user's standing preferences, the project hub's state block, open workstreams, and the notes most relevant to `task`. Default 3,000 characters. A preference note enters whole (not its first chunk), sharing the section's budget; a longer one is cut at a paragraph and points to the note. |
| `memory.search` | `{query, scope?, kind?, project?, includeCold?, limit?, maxChars?}` → ranked chunks with note id, title, trust tag and an `obsidian://` link. `scope` is a note scope, a domain (`company`) or an excluded domain (`-company`). |
| `memory.read` | `{id, section?, maxChars?}` → one note or one of its sections. |
| `memory.save` | `{text, title?, kind?, project?, evidence?, source?, why?, scope?, cwd?}` → runs the write pipeline (§ 9). Answers with what it did: created, merged into an existing note's evidence, recorded as superseding, or held as a candidate, and why. With `kind: "hub"` it creates a hub instead (§ 4): `project` is required, `scope` may only be a domain or `project:<slug>`, and an existing note with the hub's basename refuses it. |
| `memory.verify` | `{id, evidence?, volatility?}` → the caller re-checked this against reality; sets `verified` to today and `source: verified`. `volatility` (`stable`, `slow`, `volatile`) rewrites that key in the same byte-preserving edit, and the answer says "Volatility changed from X to Y" (or "stays"). Lowering it (towards `stable`; a missing value counts as `volatile`) needs at least one evidence item on this call, or the whole call is refused and nothing changes, so a note never leaves the stale queue without a reason on record; raising it needs none. Staleness (§ 6, § 10) follows the new value at once: a historical record ("what happened on a date") verified with `volatility: stable` leaves the stale queue for good. A `candidate` with at least one evidence item (in the call or already on the note) becomes `active`, and the answer says so; without evidence it stays a candidate and the answer says what is missing. A candidate whose `supersedes` note is still `active` is an interrupted replacement (§ 9): with evidence, verify finishes it with the same steps — the old note is marked `superseded` with `superseded_by`, then the candidate becomes `active` — and the answer says so; without evidence nothing about the pair changes. An old note that cannot be marked (in a cold folder, another domain, or unwritable) leaves the candidate a candidate, and the answer says what is on disk. A candidate is also not promoted while a note it supersedes that is already `superseded` names another note in `superseded_by`: that other note is the current replacement, and the answer names it and offers to supersede it with this statement or forget the candidate. A promoted candidate keeps its `contradicts`; the answer names the contradicted notes still current, and `memory.review` keeps listing the conflict. |
| `memory.supersede` | `{id?, ids?, text, evidence?, why}` → writes the replacement and links it with the notes it replaces. `id` names one note, `ids` several (both may be given; at least one is required, at most 50, a note named twice counts once). Every old note is checked before anything is written: each must exist outside a cold folder, none may be `superseded` already (refused with its replacement's id), all must be in one domain (outside every domain, or the same one), and a hub is replaced only on its own. The replacement takes the first note's kind, scope and volatility and the union of their in-domain `entities`; its `supersedes` lists every old note, and each old note gets `status: superseded` and `superseded_by` (§ 9's staged order). The old notes stay. If marking one fails, the answer is `incomplete` and names which old notes are already marked, which are unchanged and still current, and that the replacement is a candidate; `memory.verify` on it with evidence marks the rest and promotes it. |
| `memory.forget` | `{id, why, mergedInto?}` → `status: archived`, with `why` kept as `archived_reason`; `mergedInto` (an `active` or `candidate` note of the same domain, not the note itself) is kept as `merged_into`. Nothing else changes and nothing is deleted. Forgetting an archived note again only records the reason and pointer. `memory.read` shows both ("archived because: …", "merged into …"). |
| `memory.rehome` | `{id, project}` → files the note under another existing hub: `scope` becomes the hub's own scope (`project:<slug>`, or e.g. `host:<slug>` for a hub scoped so), `entities` drops the link to the old scope's hub and gains `[[<slug>]]`, and `updated` is set. Other entities, the body (its links included) and the file's place are unchanged. Refused for a hub, a cold note, an unknown, ambiguous or retired hub, and a hub in another domain. A note already filed there answers `rehomed` with "Nothing changed". Both hubs' blocks follow on the next daily pass. |
| `memory.review` | `{limit?, scope?}` → the queue a maintainer works through: candidates, conflicts, stale volatile notes, oversized and non-conforming notes, duplicate basenames, proposals and interrupted writes. Cold folders are left out (§ 2). The text answer closes with `Next:` and one line per category present, naming the tool call that settles it (JSON: `next`, category → line). Splitting an oversized note's body is not a tool call: a maintenance script does it, and the line says so. |

Server instructions tell an agent to call `memory.context` once when it starts
a task, `memory.search` before asking the user something they may have said
before, and `memory.save` when it learns something that will matter in a later
session. They are sent whenever a vault is bound in the settings, including
while it is still opening at launch; until it is ready, a tool call answers
that the vault is still opening (never that none is bound), and after a
rebind no call is answered from the previous vault.

## 9. Write pipeline

`memory.save` is the only way new knowledge enters the vault.

1. **Refuse secrets.** `text`, `title`, `why`, `project` and `evidence` are
   checked; one matching credential patterns is rejected with the reason;
   nothing is stored.
2. **Classify.** `kind`, `scope`, `volatility` and whether the text is worth
   keeping at all. With a decision model these are parallel judgments over the
   same state; without one, the caller's arguments are used and missing ones
   get conservative defaults.
3. **Find neighbours.** Retrieve the notes closest to the new text in the same
   scope and the same domain (§ 7).
4. **Relate.** For each neighbour decide: same fact, update of it, contradicts
   it, or unrelated, never across a domain boundary. Same fact → add the new evidence to the existing note, no
   new note. Update → write the new note and supersede the old. Contradiction →
   write the new note as `candidate` with `contradicts` naming the notes it
   contradicts, flag both for review. `memory.verify` with evidence promotes
   it to `active` (§ 8); the conflict stays in review until one side is
   superseded or forgotten. With no decision
   model, an exact or near-exact text match counts as "same" and everything
   else is "unrelated".
5. **Trust.** `source` defaults to `unverified`. A caller may claim
   `user-stated` or `verified` only by supplying `evidence`.
6. **Write.** One new file, written to a temporary name and renamed. The
   engine is the single writer on this Mac (one actor), so tool calls from
   several agents queue rather than race. A replacement (an update, or
   `memory.supersede`) is written in an order that never leaves two active
   notes for one fact: everything checkable is checked first, the new note
   is created as `candidate` with `supersedes`, the old note is marked
   `superseded`, then the new one gets its intended status. If a step fails
   the answer is `incomplete` and says what is on disk: the new note stays a
   candidate (listed in `memory.review`) whose `supersedes` names the old
   one. `memory.verify` on the new note with evidence finishes the pair with
   the same remaining steps, writing no further replacement. Nothing is
   deleted to undo it.

## 10. Lifecycle

- A `candidate` untouched for 30 days becomes `archived`; one verified with
  evidence through `memory.verify` becomes `active` (§ 8).
- A `volatile` note whose `verified` is older than 30 days is flagged in
  results and listed in `memory.review`; it is not archived for age alone.
- A `runbook` retrieved often is proposed as a skill in the review queue.
- A fact repeated across several project scopes is proposed for `global`.
- The engine never deletes or moves a note. Archiving is a status.
- The daily pass (`BRIEF.md`, hub blocks, domain briefs) counts as done for
  the day only when every write landed; a failed write is retried on the next
  pass. Each step compares with what is on disk first, so a retry rewrites
  only what is out of date.

## 11. Obsidian

- Every note in the Workbench and every MCP result links to
  `obsidian://open?vault=<id>&file=<path>`.
- The engine ships `.base` views into `_system/views/` on initialise: review
  queue, stale notes, by project. They are plain files the user may edit.
- The engine writes only: new files under `notes/` (or `<domain>/notes/`), a
  new hub `hubs/<slug>.md` (or `<domain>/hubs/<slug>.md`) through
  `memory.save` with `kind: "hub"`, the lead paragraph of such a hub through
  `memory.save` with `replaceLead` (the previous lead kept under its
  `## History`), front-matter fields of notes named in a tool call, the marked block of a hub,
  `_system/BRIEF.md` and each `<domain>/_BRIEF.md`, `_system/memory.json`
  (on initialise and when this Mac takes the `generator` role), and the views
  on initialise.

## 12. More than one Mac

The vault may be synced between Macs (Obsidian Sync). Each Mac runs its own
engine against its own copy.

- New notes never collide (unique file names).
- Front-matter updates rewrite the whole file from the copy read just before
  the write, so the window is small; a sync conflict leaves Obsidian's
  conflict copy, which shows up in `memory.review`.
- `BRIEF.md` and hub state blocks are generated by one Mac only: the device
  named in `_system/memory.json` as `"generator"`, with
  `"generatorClaimedAt"` (ISO 8601, UTC) and `"generatorClaim"` (`auto` or
  `takeover`). Every maintenance pass, which only the engine currently in
  use runs, settles the key from the file as it is on disk:
  - no generator: this Mac claims it (`auto`, now);
  - this Mac: kept;
  - another Mac: left alone. The only way to replace another Mac's claim is
    the user confirming "Make this Mac the generator" in the Workbench
    (`takeover`), which always stands.
  - A claim is written only if the file still has the exact bytes the
    decision was made on; if it changed in between, the decision is made
    again on the new copy (at most three times, then the next pass).
- **Two automatic claims under a sync delay.** Both Macs may read an empty
  `generator` before either claim has synced, and both claim. Whichever
  value the synced file ends up with, the earlier claim wins (equal times:
  the smaller device id). Each Mac remembers its own automatic claim time in
  its sidecar `state.json`: the earlier claimer, reading the later claim,
  writes its own back with its original time; the later claimer, reading an
  earlier claim, yields and forgets its own. After one pass on each Mac they
  agree, and a takeover is never argued with. Until then (at most until each
  Mac's next maintenance pass, hourly) both may write the brief; the brief and
  hub blocks are regenerated in full, so the winner's next pass leaves one
  consistent copy.
- Usage counts are per device and summed at read time when both sidecars are
  present.

## 13. Without the app

When Vibe Bar is not running, the MCP tools are unavailable. `_system/BRIEF.md`
is the fallback: a daily, budgeted digest (preferences, each active project's
state in one line, open workstreams) that an agent's rules can point at. It is
generated, carries no segregated-domain content (each domain has its own
`<domain>/_BRIEF.md`), and is the one place the user's global rules need to
mention. A pinned note enters it whole (its body verbatim, its H1 replaced by
the entry's title, its headings nested under it); one longer than the budget
left is cut at a paragraph boundary and points to the note, and one whose
first paragraph does not fit is left out and counted. Hubs enter under
Projects, except the user hub (`user/preferences.md`): pinned, it enters as a
note does, since it carries standing preferences. It is outside every domain,
so it never enters a `<domain>/_BRIEF.md`.

## 14. Models

Both model roles are optional and come from the Models settings.

| Role | Used for | Without it |
| --- | --- | --- |
| Decision | classify on save, relate to neighbours, rerank, domain check, verify hub sentences | caller arguments, exact-match de-duplication, lexical order, domain from `scope` / `cwd`, no generated hub state |
| Generation | hub state blocks, `BRIEF.md` prose | state block lists note titles; brief is assembled from pinned notes verbatim |
| Embedding | semantic stage | lexical and graph only |

Vault text sent to a model endpoint is the `memoryNote` data class and stays
on this Mac until the user allows that class. Segregated-domain text is the
same class under the same switch.

The model layer implements the decision seam as `ModelGatewayMemoryJudge`
(purpose `memory.judge`), behind its own switch in Settings › Models
("Memory engine uses the decision model", off by default) and the per-purpose
daily cap; whenever the model may not be asked, or answers below
`InsightConfidence.modelAnswer`, the answer is `MemoryRuleJudge`'s. No
configured protocol offers embeddings yet, so `ModelGatewayMemoryEmbedder`
reports itself unsupported and the engine runs without a semantic stage.
