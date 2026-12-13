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
and searched when a call sets `includeCold`, or, without it, as the
**archive fallback** (§ 6) when the warm answer is thin; `memory.read` opens a
cold note by id. A cold result is tagged `[archive · …]`: older source
material that a warm note should win over (an agent that finds one that
matters distills it into a new note with `memory.save`). They are never rewritten and never reviewed: a cold note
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
| `aliases` | no | list of other names for the note (Obsidian's key): another language, an abbreviation. Searched with title weight (§ 6) |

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
  chunk text, headings and each note's **names** (title, tags, aliases, the
  hubs its `entities` link, and a hub's own slug), a word/bigram FTS5 table
  over the same columns (every overlapping bigram of CJK text, which a trigram
  cannot match, and every Latin word, one-character words included so `v2.0` and `3.14`
  match as phrases, for word-start matches), the link graph
  (body links and every `entities` value, `"[[slug]]"` or a bare slug), and
  optional chunk embeddings. The title, heading and body columns of both FTS
  tables also hold the text's joined CJK spans (§ 6). The word index also has a separate column for
  compact name trigrams. Schema version 7; an index of
  another version is deleted and rebuilt from the vault when it opens.
- `usage.sqlite3` — per-note hit count and last hit time, per device,
  plus a local `query_log` table for MCP retrieval (§ 8).
- `corrections.sqlite3` — local session corrections (§ 8). One row per
  hashed session key holds up to 50 active entries with domain and promotion
  status. The row lookup and seven-day idle expiry use separate indexes.
  Expired rows are pruned when the engine opens and during maintenance.
  Reads exclude expired rows without opening a write transaction.
  The database lives outside the vault and stays off vault sync.
- `state.json` — last brief time, last full scan, pending write journal.

A rebuild swaps the index through a placeholder database in the same
directory (`index-swap-*`), never the system temp folder; a placeholder left
by an interrupted swap is removed when the engine opens.

The vault is watched with FSEvents. A changed file is re-parsed and re-chunked
when its size or mtime moves; a full reconciliation runs at bind and daily.
Indexing runs off the main thread and yields under battery or thermal
pressure, like the session index.

## 6. Retrieval

Retrieval works without a model: query analysis, coverage scoring and a
relevance floor decide what is relevant; the optional stages only refine it.

**Query analysis.** A query (a few keywords, or a whole sentence in Chinese,
English or both) is cut into terms (`MemoryQueryAnalyzer`):

- Lower-cased, then split on whitespace, every punctuation or symbol character
  (ASCII and CJK full-width: `，。、；：？！（）【】「」《》“”‘’` …) and wherever CJK
  and Latin text meet. `-`, `_` and `.` stay inside a Latin word
  (`re-login`, `agents.md`); its parts of three or more characters are added.
- Latin words: English stopwords and generic request words (`the`, `why`,
  `check`, `please`, `task`, `need` …) are dropped; words of two or more
  characters are kept (`ci`, `ui`, `mba`).
- CJK runs are cut at function characters (的 了 是 在 和 与 及 或 把 被 给 我 你
  他 她 它 们 这 那 吗 呢 吧 啊 也 都 就 还 要 会 能 让 为 对 从 到 并 而 但 又 很 再 等 不 没 …)
  and filler words (怎么 什么 为什么 为啥 一下 看看 看下 一个 这个 那个 是否 有没有
  现在 然后 还是 可以 需要 我们 你们 检查 确认 …, and time deixis: 今日 今天 昨天
  明天 刚刚 今晚 …; not week, month or year words, which prefix 周报/月报/年报), except inside a protected word
  that contains one of them (会话 对话 功能 性能 并发 其他 重要 存在 …). The three
  lists are reviewed constants in `MemoryQueryAnalysis.swift`. A segment of two
  characters is one term. A three-Han segment supplies the whole term and
  two overlapping bigram alternatives (操作用 → 操作, 作用) for the same
  concept. A longer segment becomes its overlapping bigrams (记忆系统 →
  记忆 忆系 系统) and weighs as `length ÷ 2` words. Single characters are dropped.
- Each word or segment is a **concept**; its terms are deduplicated. Terms no
  note contains are dropped, then at most 16 slots are filled: whole words
  before pieces, the rarest first. A three-Han concept uses one slot for
  its whole term and its bigram alternatives.

CJK terms of three or more characters are matched through the trigram table,
two-character CJK terms and every Latin term through the word/bigram table
(a Latin term as its words, the last a prefix) — both indexed lookups, no
scan of chunk text, and counted with the same word-start rule the coverage
check applies, so `anecdote` never makes `dot` look common. A compound term (`v2.0`,
`re-login`) matches the word index as a phrase, blind to its separator, so each
hit is checked against the literal text before it counts (`v2: 0` does not).

**Joined CJK.** Chinese writing puts quote marks and brackets inside a
compound and spaces between words: `微信「家里」群`, `《三体》书`, `“小Q”网关`,
`家里 群`. A CJK term also matches where its characters stand in order with
only such marks between them: `「」『』“”‘’《》〈〉【】〔〕（）()"'`, Markdown `*` and backticks, space, tab,
ideographic and no-break space. Sentence punctuation (`，。；：！？、` and the
ASCII forms) and line breaks stay boundaries, so `家里群` does not match
`在家里，群主说`. `MemoryQueryAnalyzer.cjkJoinedSpans` finds every run of
those marks with a CJK character on both sides, removes it, and returns the
joined characters around it (two on each side, enough for any term, since a
CJK term has at most three characters; touching windows merged), one span per
line: `微信「家里」群（wxId …）` gives `微信家里群`. The index appends a text's
spans to each column of the trigram and word/bigram tables (a note's names
are cut per name, so a title never joins a tag), and the coverage matcher
appends them to the names, headings and body it measures, so a note the index
finds also passes the floor. Spans hold CJK characters only, so Latin terms
match exactly as before, and only the few characters around a join repeat, so
term counts barely move. `matched` still names the query word (`家里群`).
For a three-Han concept, a note containing the whole term uses its
specificity and the strongest field of either the whole term or the
leading bigram. A leading bigram alone can cover the concept at 60% of
the normal score. Either way the concept is scored once. The trailing
bigram can boost an already relevant lexical match and supplies no
coverage of its own. A lone leading fragment in body text can contribute
score and coverage alongside other evidence.

Latin terms match only where a word starts (`dot` matches
`Dot.` and `dotfiles`, not `anecdote`); a two-letter Latin term only as a whole
word (`ci` does not match `decision`).

**Name phrases.** Before removing fillers, keep the continuous Han runs and
the entire query lower-cased with whitespace and punctuation removed. Compare
these forms with each compacted title, alias and hub basename separately.
The shorter form must be entirely contained in the longer one and have at
least four characters, or three when all are Han. It must contain a letter
or number. Pure Han uses substring matching. Forms with Latin letters or
digits must align to word boundaries in the original text, including the
internal breaks removed by compaction. “Solar-Grid Protocol” matches
“solar grid protocol”, while “auth” inside “oauth” fails the boundary check.
The alias 出一个文档 matches both 出一个文档 and 帮我出一个文档吧. A match
that is itself a single common concept follows ordinary lexical scoring
and its relevance floor.

The word/bigram FTS table indexes encoded compact name trigrams in a
dedicated column, once per note. Selective conjunctions and a bounded union
return at most 128 candidate paths. One indexed batch reads titles, aliases
and hub basenames for exact validation. Verified phrases can take up to
one quarter of the measurement budget ahead of lexical candidates. They
can also boost notes measured on their lexical evidence.

**Coverage and idf, per note.** For each kept term, its document frequency
`df` is the number of eligible notes containing it, counted per query from the
FTS tables (exact for the index as it is; no cached table to keep in step), and
`idf = ln(1 + N / df)` over the `N` eligible notes. A term found in more than
15 % of the notes (in a corpus of at least 20) is **common**: it scores with its
low idf but cannot make a note relevant. Counting stops just past that share, so
a word in half the vault (a project's own name, say) costs no more than a rare
one. That capped count only gives the idf: the candidate notes are read
separately with the call's filters (folder class, status, `kind`, domains,
`scope`, `project`) applied in SQL before any limit, so a filtered search
still finds every eligible note holding the term; a common term's candidates
are read (up to 400 eligible notes) only when no informative term reaches an
eligible note. Where a term matched weighs: the
note's names ×3, a heading ×2, the body ×1. A note's score is, summed over the
query's concepts, the concept's size times the mean over its terms of
`idf × weight` for the matched ones. Its **coverage** is the same sum without
the field weights divided by the sum with every term matched. Candidates are
estimated from the term sets, then the best eligible notes — `max(limit × 5,
40)` for `memory.search`, 40 for `memory.context` — are measured exactly
against their names, headings and chunks (a byte search on the lower-cased
UTF-8 text). When any note matches an informative term, notes matching only
common ones are neither measured nor returned.

**One item per note.** A note is one result: its chunk holding the most
(idf-weighted) matched terms, with the second best appended after `…` when
both fit in 1,600 characters (search only). `limit` counts notes.

The optional stages follow:

1. **Semantic** — cosine over chunk embeddings when an embedding provider is
   configured; it lifts a candidate by up to half its score.
2. **Graph** — the hubs linked from the top results are added as candidates.
3. **Judge** — when a decision model is configured, candidates are scored for
   relevance to the query and task in one batched call; candidates under the
   threshold are dropped.

The MCP search uses indexed terms for candidate discovery and offers retry
guidance when no candidate passes. Workbench search and context retain
their existing title and tag substring fallback.

The call's filters — status, `scope`, `kind`, `project`, folder class —
decide which notes are eligible before any candidate cap is applied, so a run
of archived or out-of-scope notes never hides an eligible one. `archived`
notes are never returned; `superseded` ones are left out of `memory.search`
and `memory.context` (the replacement is what is current; `memory.read` still
opens the old note by id, and the Workbench lists it flagged).

Ranking then applies: `pinned` up, `status: candidate` down, `volatile` notes
whose `verified` is older than 30 days down and flagged. The search
and context renderers apply their own budgets to the ranked candidates.

**Matched terms.** Every search and context item lists the query terms it
matched (`matched: 召回, 记忆, harness` in text, `matched` in JSON; adjacent
bigrams merged back into the word), so the calling agent can discard a hit
that matched only something generic.

**Relevance floor.** A note is relevant to a task when it matches two
informative concepts (one, when the query has only one any note contains)
covering at least a fifth of the query, or one informative concept in its
names covering at least a third; and its score is at least 0.35 of the best
relevant note's. A verified name phrase qualifies on its own and bypasses
the relative cutoff. Verified name candidates enter measurement first and
gain a name-weighted bonus proportional to the share of the compact query
that matches (with a small minimum). A common term counts as a concept here only when it is in
the note's names and an informative term matched too (`grok` in the title of
the Grok note of a vault full of Grok notes). A note whose informative
matches are all in its body (none in its names or a heading) must also match
more than half of the concepts the task names — common words and words no
note holds included — so a long note that mentions a city and an office in
passing is not about a four-concept task. A note of more than 12 chunks (a
harness memory dump, a long log) is measured by its best single chunk plus
its names, warm and cold alike, so terms scattered over unrelated sections do
not add up. `memory.context`'s task section admits only relevant notes,
at most 6, and uses a relative floor of 0.25 instead of 0.35 (its own-project
boost would otherwise push shared hubs under the bar); a hub that passes the
term test through its names is never cut by the relative floor. A note of a
segregated domain enters the brief only when the cwd's project hub is in that
domain (§ 7). Notes of another domain are
left out before the measuring cap, so they never take an in-domain note's
place. The section may be empty, and then, when no note passed the floor at all,
the answer says so and suggests `memory.search` with 2–4 specific keywords (a
relevant note already shown as a workstream or the project hub needs no
notice). Its "more item(s)" count is only
relevant notes that did not fit. The MCP `memory.search` list also uses the
relevance floor and keeps the existing rank order. The Workbench retains
its broader candidate list and the legacy substring fallback over note
names. The MCP search uses indexed candidates and its scoped retry probes.

**Archive fallback.** Without `includeCold`, when fewer than three (or
`limit`, if smaller) warm notes pass the floor, the same query runs over the
cold folders and at most three cold notes that pass the same floor are added,
merged by score with the warm notes that pass the floor (a tie going to the
warm note), each tagged `[archive · …]` and flagged `archive`. Warm and
archive entries each qualify against their own corpus's floor. The merge
orders the lists by score. A cold note whose normalised title or
basename equals that of a warm note the query matched is skipped: the archive
adds only what the warm notes lack. `memory.context` does the same in its
task section, at most two, only when it holds fewer than three items. A call
that passes `includeCold` (true or false) turns the fallback off: `true`
mixes cold notes in by score, `false` leaves them out. A cold folder is a
top-level folder; a domain's folder is never cold, so domain rules (§ 7) hold
for every result, and a `scope` naming a domain never reaches the archive.

**Search list and excerpts.** `memory.search` spends `maxChars` first on
single-line entries for the highest-ranked relevant notes, up to `limit`.
Each full line shows rank, title, kind, scope, trust tag, id and matched
terms. The first entry keeps its id when its line must be shortened.
The omission line counts relevant notes outside the list because of either
cap. The remaining space is for excerpts in rank order, with rank and any
section heading. Search uses the existing best-chunk selection and can
clip the last excerpt at a sentence or character boundary. JSON keeps one
ranked `items` array with full metadata and Obsidian links. List-only items
have the `headline` flag and empty text. Only items with a body excerpt
count toward per-note retrieval totals.

**Query quality and retries.** `zero` means no note survived the relevance
floor. On zero, search may show up to five of the highest-ranked candidates
in a separate weak-match list (JSON: `weakCandidates`). These entries use
headlines only and contribute neither per-note hits nor query hit ids.
`weak` means the first surviving note covered at most half of the
query concepts by the existing unweighted counts, which include common and
absent words. Other queries are `ok`. The grade comes from the ranking
before output budgets and also applies to the context task lookup for
logging. Search appends up to 400 characters of retry guidance on `zero`
and `weak` outside the answer budget (JSON: `retryHint`). It probes up
to eight analysed terms in the scoped FTS index to flag absent concepts.
Bounded probes of the indexed names column produce up to five titles,
aliases or hub names with shared words or prefixes (three characters for
Latin prefixes, two for CJK) and up to two matching entry pages. The probes
apply the search filters and use metadata to select display names.

**`memory.context`.** A `cwd` maps to a project hub through
`MemoryVaultPaths.candidateSlugs`: inside a git checkout (found by a read-only
stat of `.git` up the path; no git process), the checkout root's name and the
folders between it and `cwd`, deepest first, dot folders and the folder just
below one left out; a worktree (`.git` file) under a dot folder of an
enclosing repository (`<repo>/.agents/worktrees/<task>`) resolves to that
repository; a checkout root at `/`, `/Users` or a home folder does not count.
Outside a checkout only the cwd's own folder counts, so a scratch folder under
a parent named like a hub (`…/Codex/2026-12-01/task`) maps to nothing. A cwd
that maps to a project hub always shows that hub's state block: a block longer
than the section's share (a quarter of the main brief budget) is cut at a line with a
pointer rather than left out. In its task section, notes of that
project (the hub, a note scoped to it, or one linking it in `entities`) are
scored up (×2); every other note keeps its score, another project's included.
The vault is one memory: a tool, service or decision recorded while working on
another project is as eligible as a `global` note, ranked after the cwd's own.
They all still pass the floor first. Open workstreams are the hub's own;
without a hub, only workstreams relevant to the task by the same floor (none
without a task).

**Related entry pages and skills.** Up to four other active hubs are listed
as title, first alias (when present), and id. First take hubs in the project's
domain by how many of its active notes link to them in `entities`. A project
note is identified by its scope or by an entity linking to the project.
Task matches can fill the remaining places in the same visible domains as
task retrieval. The hub's names must match at least two distinct non-common
concepts of the task (a Latin word of two characters or fewer does not count),
or one of its eligible names must appear whole in the task. The latter
uses the bounded name index and checks containment from name to task.
Frequency follows the warm task corpus above. A separate list
shows up to three installed skills. First, rank by the number of distinct
non-common task concepts found in the skill name or description, excluding
three-Han fallback bigrams. Full project slug matches break ties and fill
remaining places. The directory name or front-matter name can equal the
slug or begin with it plus a hyphen. A blank name displays the directory
name. Skills are local metadata shared across project briefs. The shared Skills scanner
reads metadata for entries under `~/.agents/skills` via `RealHomeDirectory`.
Each engine caches the ready entries for five minutes. Empty sections are
omitted. Both lists together can use up to 20% of `maxChars` and at most
600 characters including headings. Their actual cost is subtracted before
the existing section shares are applied.

`memory.context` is sized for harnesses that pass small budgets: a
`maxChars` under 2,400 is raised to 2,400 and the answer says so once; the
default stays 3,000 and the tool tells agents to omit it. Its text items
carry the note id (what `memory.read` takes) but not the `obsidian://` link
(JSON keeps it), and an item cut short ends in one short pointer to
`memory.read`. An item that does not fit is shown as a one-line headline
(title · kind · scope trust · id · matched terms) before it is left out, and
an item with nothing but headings is always a headline. The user hub's title
list stands in only when there are no preference notes to show, and a
preference is never only a heading: its first paragraph is cut at a sentence
instead. "No memory for this task yet." is never said when relevant items
did not fit; the answer then says how many and to omit `maxChars` or use
`memory.search`.

Every result line carries a trust tag the agent can act on:
`[verified 2026-11-20]`, `[unverified]`, `[volatile · verified 2026-09-01 ·
re-check before relying on it]`, `[archive · user-stated]`.

## 7. Segregated domains

The folders listed under `restricted` (default `company`) are segregated
domains. The one rule is that the engine does not cross-reference them.

- **Retrieval.** Notes in a domain take part in `memory.search`,
  `memory.context` and `memory.read` and rank like any other note, but every
  result's trust tag names the domain (`[company · verified 2026-11-20]`). A
  call may pass `scope: "company"` to search only that domain or
  `scope: "-company"` to leave it out. `memory.context` admits a domain note into
  its brief only when the project `cwd` maps to is in that domain (and then
  prefers that domain's notes). The `memory.search` tool leaves every domain
  out unless its `scope` names one (`scope: "company"` searches only that
  domain; `-company` still works), its archive fallback included: domain
  content is read only by a call made for that domain's task. The
  `memory.read` tool also requires the note's domain in `scope`, even when
  the caller already holds the id. An inaccessible id and a missing id
  receive the same error and general scope guidance. The Workbench, the
  user's own view, searches and opens notes in every domain with their trust
  tags.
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
| `memory.context` | `{cwd?, task?, maxChars?}` → the brief for task start and resumption after compaction: recent corrections on the connection (up to 600 characters from the same budget, including a count of any corrections that did not fit), the user's standing preferences, the project hub's state block, open workstreams, related entry pages and local skills, and up to 6 notes relevant to `task` past the relevance floor (§ 6), each listing the terms it matched; when none passes, a notice suggests `memory.search` with 2–4 specific keywords. Pass `task` as a short phrase with its key nouns. Default 3,000 characters; a smaller `maxChars` is raised to 2,400 (say so once). Items carry an id, no link; one that does not fit is a one-line headline. A preference note enters whole (not its first chunk), sharing the section's budget; a longer one is cut at a paragraph (or its first paragraph at a sentence) with a pointer. |
| `memory.search` | `{query, scope?, kind?, project?, includeCold?, limit?, maxChars?}` → ranked note list, excerpts and weak/empty-query guidance (§ 6). A zero result can include a separate list of weak candidates. Only body excerpts count toward per-note hits. Search for the user's name for the object and its action or symptom. Keep the defaults (10 notes, 4,000 characters). `scope` is a note scope, a domain (`company`, searched alone) or an excluded domain (`-company`); without a domain in `scope`, segregated domains are left out (§ 7). Without `includeCold`, up to 3 `[archive · …]` notes are added when few warm notes pass the floor; `includeCold: true` mixes cold folders in, `false` turns that off. |
| `memory.read` | `{id, scope?, section?, maxChars?}` → one note or section. Pass the exact domain in `scope` for a segregated note. Scope filters follow search. Missing and inaccessible ids receive the same error and general scope guidance. |
| `memory.correction` | `{text?, replaces?, withdraw?, cwd?, format?}` records 1–400 characters about what the user corrected and where it applies. Pass `text` to record, `text` with `replaces` to replace an active correction, or `withdraw` alone to remove one. Returns an id and the active count for the session and domain. The local store refuses credentials before writing. Works with vault writes disabled. Use `memory.save` in the same turn for lasting facts or preferences the user states. Reassess task-only corrections in `memory.wrapup`. |
| `memory.wrapup` | `{points, cwd?, project?, scope?, format?}` checks 1–12 short points (up to 400 characters each). Supply `cwd` or `project`. Project and scope attribution follow `memory.save`. The local preflight reserves `already-known` for statements identical after normalizing case, whitespace and punctuation. Near-matches enter `possibly-known` with the existing note in `related`. Verified toggle opposites (including “is not disabled” versus “is disabled”) return `conflict` with title and id. Suspected secrets return `credential`. Related lookup searches active notes only, without archive fallback. It can see public notes and the attributed domain, like `memory.context`. Up to two non-weak results enter `related` with title and id. Hubs need informative evidence beyond their names. A point with related notes returns `possibly-known` and suggests `memory.read` for comparison. Otherwise it is `new`. A scope or link problem returns `error` for that point. Results use point numbers. With a session id, appends the active corrections still awaiting a decision in the same domain as its points, with their text and ids. The tool works with writes disabled and makes no model calls or changes to the vault, index, query log or hit counts. |
| `memory.save` | `{text, title?, kind?, project?, evidence?, source?, why?, scope?, cwd?, tags?, entities?, aliases?, correctionId?}` → runs the write pipeline (§ 9). `tags` (a leading `#` dropped, spaces as `-`), `entities` (slugs of existing, current hubs in the note's own domain, written as `"[[slug]]"` after the scope's hub; an unknown, ambiguous, retired or other-domain hub refuses the call — no hub is created) and `aliases` are trimmed, deduplicated case-insensitively and capped at 8 each, and go into the new note's front matter only (a merge into an existing note leaves its names alone; a hub created with `kind: "hub"` takes them too). Answers with what it did: created, merged into an existing note's evidence, recorded as superseding, or held as a candidate, and why. New notes without aliases get a hint to add the user's usual names with `memory.tag`. With `kind: "hub"` it creates a hub instead (§ 4): `project` is required, `scope` may only be a domain or `project:<slug>`, and an existing note with the hub's basename refuses it. |
| `memory.verify` | `{id, evidence?, volatility?}` → the caller re-checked this against reality; sets `verified` to today and `source: verified`. `volatility` (`stable`, `slow`, `volatile`) rewrites that key in the same byte-preserving edit, and the answer says "Volatility changed from X to Y" (or "stays"). Lowering it (towards `stable`; a missing value counts as `volatile`) needs at least one evidence item on this call, or the whole call is refused and nothing changes, so a note never leaves the stale queue without a reason on record; raising it needs none. Staleness (§ 6, § 10) follows the new value at once: a historical record ("what happened on a date") verified with `volatility: stable` leaves the stale queue for good. A `candidate` with at least one evidence item (in the call or already on the note) becomes `active`, and the answer says so; without evidence it stays a candidate and the answer says what is missing. A candidate whose `supersedes` note is still `active` is an interrupted replacement (§ 9): with evidence, verify finishes it with the same steps — the old note is marked `superseded` with `superseded_by`, then the candidate becomes `active` — and the answer says so; without evidence nothing about the pair changes. An old note that cannot be marked (in a cold folder, another domain, or unwritable) leaves the candidate a candidate, and the answer says what is on disk. A candidate is also not promoted while a note it supersedes that is already `superseded` names another note in `superseded_by`: that other note is the current replacement, and the answer names it and offers to supersede it with this statement or forget the candidate. A promoted candidate keeps its `contradicts`; the answer names the contradicted notes still current, and `memory.review` keeps listing the conflict. |
| `memory.supersede` | `{id?, ids?, text, evidence?, why}` → writes the replacement and links it with the notes it replaces. `id` names one note, `ids` several (both may be given; at least one is required, at most 50, a note named twice counts once). Every old note is checked before anything is written: each must exist outside a cold folder, none may be `superseded` already (refused with its replacement's id), all must be in one domain (outside every domain, or the same one), and a hub is replaced only on its own. The replacement takes the first note's kind, scope and volatility and the union of their in-domain `entities`; its `supersedes` lists every old note, and each old note gets `status: superseded` and `superseded_by` (§ 9's staged order). The old notes stay. If marking one fails, the answer is `incomplete` and names which old notes are already marked, which are unchanged and still current, and that the replacement is a candidate; `memory.verify` on it with evidence marks the rest and promotes it. |
| `memory.forget` | `{id, why, mergedInto?}` → `status: archived`, with `why` kept as `archived_reason`; `mergedInto` (an `active` or `candidate` note of the same domain, not the note itself) is kept as `merged_into`. Nothing else changes and nothing is deleted. Forgetting an archived note again only records the reason and pointer. `memory.read` shows both ("archived because: …", "merged into …"). |
| `memory.rehome` | `{id, project}` → files the note under another existing hub: `scope` becomes the hub's own scope (`project:<slug>`, or e.g. `host:<slug>` for a hub scoped so), `entities` drops the link to the old scope's hub and gains `[[<slug>]]`, and `updated` is set. Other entities, the body (its links included) and the file's place are unchanged. Refused for a hub, a cold note, an unknown, ambiguous or retired hub, and a hub in another domain. A note already filed there answers `rehomed` with "Nothing changed". Both hubs' blocks follow on the next daily pass. |
| `memory.tag` | `{id, addTags?, removeTags?, addEntities?, removeEntities?, addAliases?, removeAliases?, evidence?}` → changes a note's names so recall finds it: starts from those lists as they are on disk (an Obsidian edit since the last index pass is kept) and rewrites only `tags`, `entities`, `aliases` (and `evidence` when given: appended whole, trimmed and deduplicated, never cut) and `updated`, through the same byte-preserving front-matter edit as `memory.verify`; every other line stays. Added entities follow `memory.save`'s rules; the link to the scope's own hub is not removed here (`memory.rehome` moves it). Refused for a cold or archived note, with nothing to change, or when write tools are off. The answer lists exactly what changed (`tags +a, −b; entities +[[x]]`); action `tagged`. |
| `memory.review` | `{limit?, scope?}` → the queue a maintainer works through: candidates, conflicts, stale volatile notes, oversized and non-conforming notes, duplicate basenames, proposals, interrupted writes, and **weakly-linked** notes (active, outside every domain and cold folder, `scope: global`, no tags, entities or aliases: recall can match them only by their body; `Next:` names `memory.tag`). `query-miss` groups recent zero/weak queries (see below). `missing-alias` follows it and lists up to 30 active hubs, runbooks, capabilities, decisions and preferences with no aliases, in that kind order and newest update first within each kind. Name a segregated domain to review its missing aliases. These upkeep categories appear only in this tool and stay out of the Workbench queue and its counts. Cold folders are left out (§ 2). The text answer closes with `Next:` and one line per category present, naming the tool call that settles it (JSON: `next`, category → line). Splitting an oversized note's body is not a tool call: a maintenance script does it, and the line says so. |

**Query log.** Each MCP search and context task lookup (a nonblank
`task`) queues a local event in `usage.sqlite3` off the retrieval path.
Events store the time, tool, query clipped to 200 characters, request scope,
domain, grade, first three relevant ids before output limits,
and the bridge's `vibebar/client` name when available. `MemorySecretScanner`
checks the full query before clipping. Leading and trailing whitespace is
trimmed from query and scope. Empty values and queries flagged as credentials
are stored as null. Review skips null queries. The log keeps at most 5,000
events and expires those older than 30 days on open, write and query review. Search logs an
explicit domain and context logs its cwd project's domain. Context logging
can resolve a retired hub to retain domain ownership without using it for
the brief. A review must name a segregated domain in `scope` to see its
queries. Otherwise review shows outside-domain queries, optionally filtered
by note scope. Review groups identical stored strings across both tools,
shows at most ten groups after weakly-linked notes, and orders them by last
query time and then id, both descending. Its `Next` line asks the
agent to find the intended note and add aliases through `memory.tag`.

**Recent corrections.** When the user states a lasting preference or fact,
call `memory.save` in the same turn. Use `memory.correction` for task-only
corrections and reassess them in `memory.wrapup`. Direct `memory.save` calls
work without a correction session identifier.

For `tools/call` the server uses `params._meta.threadId`, then
`params._meta.sessionId`, then the bridge's
`params._meta["vibebar/session"]` UUID. The fallback UUID stays stable
for the lifetime of its stdio bridge. If a client reuses its
bridge for multiple conversations or after clearing a chat, they share
corrections in the same domain. Context labels these as recent corrections
on the connection. Ignore corrections unrelated to the current task and use
`memory.correction` with `withdraw` when an entry no longer applies.
Without a session identifier, context and wrapup still return other memory.

Recording and context use the cwd project domain. A retired private hub
retains its domain when no live hub answers. Wrapup uses the same domain for
its points and pending corrections. An explicit segregated scope selects
that domain, even with only a project and no cwd. An explicit note scope
such as "global" selects the public domain. An invalid scope leaves out the
corrections. With no scope, the cwd project supplies the domain.

Active corrections are shown newest first. Each session retains up to 50
across its domains, evicting the oldest on overflow. Replacement and
withdrawal remove old text, and withdrawing the last entry removes the
session row. Reads use a primary-key lookup and keep activity in memory.
Maintenance batches those timestamps and prunes rows after seven idle days.
Mutations persist immediately. A restart before maintenance can lose the
latest read timestamps. An unreadable store stays unavailable until the
engine reopens.

When `memory.save` succeeds with an active note in the selected correction
domain, it marks the matching correction as saved. Save uses the same local
scope and cwd rules as wrapup, including explicit domains without a cwd.
Text matches with the same whitespace folding used by the display. Pass
`correctionId` when rewording the correction. Saved corrections still appear
in context and leave the pending wrapup list. On resuming from compaction,
call `memory.context` again first with the same cwd and task.

**Tool discovery.** Memory instructions come first in `initialize` whenever
a vault is bound, including while it opens. Call `memory.context` at task
start and use `memory.search` when the topic changes or before asking about
something the user may have recorded. Retry with different user terms if
the first search result is irrelevant or clipped. At task close, call
`memory.wrapup` before saving remaining points. `memory.context`,
`memory.search` and `memory.read` advertise `_meta["anthropic/alwaysLoad"]: true`
in `tools/list`. Claude Code loads them upfront unless the client
configuration overrides the mark. Until a bound vault is ready, calls say
it is opening. After a rebind they are served by the new vault.

## 9. Write pipeline

`memory.save` is the only way new knowledge enters the vault.

1. **Refuse secrets.** `text`, `title`, `why`, `project`, `evidence`, `tags`,
   `entities` and `aliases` are checked; one matching credential patterns is rejected with the reason;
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
   superseded or forgotten. Without a decision model, an exact or near-exact
   text match counts as the same statement. Explicit polarity checks
   (“v2.0 is enabled” versus “v2.0 is disabled”) run in the read-only preflight.
5. **Trust.** `source` defaults to `unverified`. A caller may claim
   `user-stated` or `verified` only by supplying `evidence`.
6. **Write.** One new file, written to a temporary name and renamed. Its
   front matter carries the caller's `tags`, `aliases` and requested
   `entities` (§ 8), so recall can find it by name, not only by its body; a
   replacement inherits the old notes' tags and aliases. The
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
- The tool-only `missing-alias` category asks for `memory.tag` with
  `addAliases` to record the user's usual words for active, non-archive
  notes of the supported kinds. A review without a named domain lists
  public notes in this category. Name a segregated domain in scope to list
  its notes.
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
| Decision | classify on save, relate to neighbours, rerank, domain check, verify hub sentences | caller arguments, lexical de-duplication, lexical order, domain from `scope` / `cwd`, no generated hub state |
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
