# Unified device usage statistics and Linux history sharing

> **Status: design.** Nothing on this page ships yet. It specifies the first
> version (V1) across `vibebar-protocol`, the sync kernel
> (`Sources/VibeBarSyncKit`), the Mac (`Sources/VibeBarCore`), the iPhone app
> and the Linux probe, and names what the probe's real move to v2 (P2) and
> later phases add. File and line references are to `origin/main` at commit
> `bedd034e` unless another revision is named. Probe references are to the
> probe's `feat/v2-writer` branch at commit `e7e8473` (the committed tree;
> uncommitted changes in a local checkout were not read). Relay references are
> to the Relay's `origin/main` at commit `698e626`.

V1 does two things. Every device in a group reads one set of daily usage
statistics, computed once by one full Mac with the cross-device rules the Mac
already applies. A Linux machine that still runs the v1 probe appears in
those statistics on every device, because the Mac that imports it forwards
its history into the group. The probe's upload path does not change in V1.

## 1. Problem

Each statement below was checked in the code. Where something could not be
confirmed, the paragraph says so.

### 1.1 A writer's usage never reaches cost or token totals

A writer (a `source` roster entry that writes `usage`, V2 § 4.1) publishes
only `usage_hour` records. The Mac indexes `usage_cost_day`,
`usage_token_day` and their coverage markers only from full devices
(`SyncUsageIndex.swift:405–420`, each branch guarded by `kind == .full`). A
writer's `usage_hour` events are indexed as request detail with source rank
1 (`SyncUsageIndex.swift:429–451`, rank at `:436`).

The shared totals are built only from day records: the authoritative
contribution takes the selected devices intersected with the owners of a
`usage_cost_coverage` marker (`SyncCostAuthority.swift:230–231`), token days
require every selected device to hold token coverage
(`SyncTokenAuthority.swift:67–68`), and the Usage summary takes cost and
tokens from those authority days (`UsageEventLedger.swift:3519–3523`). A
viewer reads only `usage_cost_day` and `usage_token_day`
(`SyncViewerPayloads.swift:526`). A writer's tokens and cost therefore
appear in no total on any device.

Not confirmed: whether a writer's events add to the request *count* on the
Mac's Usage page. The summary takes `requests` from detail
(`UsageEventLedger.swift:3519–3520`); whether that detail query includes
rank-1 remote events was not traced.

### 1.2 A viewer does not deduct cross-device duplicates

The viewer adds each device's day rows (`SyncViewerPayloads.swift:599–610`)
and says so: requests two devices both logged are not deducted
(`SyncViewerPayloads.swift:508–514`, and `docs/device-sync-collections.md`
lines 30–32). The Mac subtracts a losing device's tokens and accounted amount
when a portable request id proves a duplicate (`usage_cost_adjusted`,
`SyncCostAuthority.swift:77–111`; `usage_token_adjusted`,
`SyncTokenAuthority.swift:23–45`). For the same group and day an iPhone total
can therefore exceed a Mac's. This holds with no Linux machine in the group.

### 1.3 Replacement markers never reach the v1 channel in the shipped app

The app constructs the usage service with `requiresCostAuthority: true`
(`AppEnvironment.swift:39`). With that flag the service returns `.empty`
unless the scope is authoritative (`DeviceSyncUsageService.swift:158`), and
the authoritative branch returns `replacements: [:]`
(`SyncCostAuthority.swift:278`; the branch is taken at
`SyncUsageIndex.swift:275–277`). Only the non-authoritative branch reads
`usage_replacements` (`SyncUsageIndex.swift:355–361`), and the shipped app
never reaches it. `AppEnvironment.swift:779–783` passes
`synced.replacements` to the v1 ledger, whose cut at the handoff hour
(`RemoteUsageLedger.swift:551–552`) therefore never applies. A migrated probe
would be counted twice from H on in the v1 path, once as v1 facts and once as
writer events (if writer events reached totals at all, see 1.1).

Two further faults sit in the same path. When several device records name
the same `via`, the index keeps the earliest hour
(`SyncUsageIndex.swift:211`), so a wrong early claim deletes valid v1 usage.
The index bounds `via` records from above (`SyncUsageIndex.swift:185–187`)
but never bounds the replacing writer from below.

### 1.4 The Mac never republishes v1 probe usage

The hour publisher reads `UsageEventLedger.usageSyncPage`
(`SyncUsagePublisher.swift:222–225`), which selects the local `usage_events`
table (`UsageEventLedger.swift:3982–4000`), and writes every part with
`"via": .null` (`SyncUsagePublisher.swift:401`). v1 facts live in a separate
database, `remote_usage_facts` (`RemoteUsageLedger.swift:66–88`). Protocol
§ 14 says the Core republishes each probe's usage as `usage_hour` records with
`via` set (V2.md lines 539–543); the code does not, so no other device has
ever seen v1 usage.

### 1.5 Once a published total is adopted, v1 usage leaves the importing Mac's group total too

Found while checking 1.4. The usage the Mac publishes as `usage_cost_day`
comes from `local`, the merge of local and direct-remote (Cursor) snapshots
(`CostUsageService.swift:682–686`); the v1 probe snapshots
(`remoteSnapshots`) are not in it. The displayed total is the published
total as soon as one exists (`publishedDeviceTotal`, set at
`CostUsageService.swift:259`; used at `:705`), and the device overview then
drops the v1 probes lane (`CostUsageService.swift:213–215`). This applies from
the moment a published total has been adopted on that Mac, not from the moment
device sync is switched on: until then the displayed total is the standalone
merge of `base` (local plus `remoteSnapshots`, `:688`) and synced devices
(`:705–706`), which includes v1. The v1 contribution survives only in the
standalone aggregation (`preSyncAggregations`, `CostUsageService.swift:698`).
Not confirmed: which visible surfaces still draw the standalone figure.

### 1.6 Facts about v1 data the design depends on

- A v1 fact has a stable per-producer identity:
  `PRIMARY KEY(workspace_id, producer_id, event_key)`
  (`RemoteUsageLedger.swift:87`), upserted on conflict
  (`RemoteUsageLedger.swift:756–780`). `event_key` is 32–96 characters,
  each a Unicode alphanumeric, `_` or `-` (`CharacterSet.alphanumerics`,
  `RemoteIngestPayload.swift:221–226`), so it is not limited to ASCII.
- v1 validation (`RemoteIngestPayload.swift:174–219`) bounds model and
  service tier in characters, not bytes (`:207–208`), bounds token counts at
  2^53 − 1, and does not check `accounting` at all. Forwarding bounds that
  are tighter than these (§ 4.8) can exclude real v1 facts.
- The v1 ledger never deletes a fact: the file contains no `DELETE`. A
  correction is an upsert of the same key, and only `importBatch`
  (`RemoteUsageLedger.swift:158`) writes facts. A source reset raises the
  stored generation (`RemoteUsageLedger.swift:210–228`) and leaves older facts
  in place; `costSnapshots` does not filter on generation
  (`RemoteUsageLedger.swift:529–576`). The ledger keeps no content revision
  counter.
- The ledger's totals skip facts dated after the Mac's clock
  (`occurredAt <= now`, `RemoteUsageLedger.swift:552`).
- v1 Grok "total only" records count as tokens: `tokenTotal` returns
  `totalOnly` first (`RemoteUsageLedger.swift:691–696`) and cost is zero when
  `totalOnly` is set (`:710`). The probe documents these as context-size
  snapshots that v1 historically counted (probe `docs/PROTOCOL-V2.md` lines
  139–140).
- A v1 Core that joins late adopts the first sequence it can decrypt
  (`RemoteUsageLedger.swift:186–205`); history before it is not in that
  ledger.
- v1 bucketing on the Mac uses the Mac's calendar: `RemoteCostSnapshotBuilder`
  is created without a calendar argument (`RemoteUsageLedger.swift:566`).
- The standalone Grok dashboard supplement deducts v1 tokens: its input
  `base` includes `remoteSnapshots` (`CostUsageService.swift:688, 705–706`),
  and the remainder of a dashboard row is its tokens minus the known tokens of
  that day (`GrokDashboardUsage.swift:60–92`, `covered` at `:86`). The synced
  path computes `covered` from full devices' day rows only
  (`native_days` and `covered`, `SyncCostAuthority.swift:185–214`).

### 1.7 Kernel and index facts the design depends on

- A `complete: false` head is verified but not shown: the store returns
  before moving staged records to the visible phase
  (`guard head.complete`, `SyncStore.swift:547`). Readers keep the previous
  visible state (V2 § 7).
- `submit` stores the commit in the outbox before sending it and replays any
  stored commit first (`DeviceSyncEngine.swift:905–913`; `flush` at `:968`).
  A `507` maps to `storagePressure` (`SyncRelayClient.swift:331`) and falls
  through to `default: throw error` in `send` (`DeviceSyncEngine.swift:1011`)
  with the commit still in the outbox, so the next `submit`, and every other
  path that flushes (`DeviceSyncEngineMac.swift:38`,
  `DeviceSyncRanges.swift:99`), resends the refused commit first. The writer
  head advances only on acknowledgement (`SyncStore.swift:799`). The Relay
  raises `507` inside the caller's single transaction
  (`v2_commits.py:1, 143–147`), so a `507` answer means nothing was stored.
  A commit that does not grow the owner's stored bytes is always accepted
  (V2 § 8).
- The store keeps the validator's output, not the received bytes:
  `decode(record)?.encoded()` (`SyncStore.swift:520`). `usage_hour` and
  `usage_legacy` validation returns a trimmed copy (`pick`,
  `SyncUsage.swift:149, 172–174`) and throws on a field error (`syncRequire`,
  `SyncUsage.swift:137–173`); the cost-day validator returns the payload
  unchanged or `nil` (`SyncCostAuthorityRules.swift:21–39`), and the token-day
  validator returns `nil` or a rebuilt record
  (`SyncTokenAuthorityRules.swift:44–60`). A throw from the decode marks the
  owner's whole stream `incomplete` (`SyncStore.swift:563–567`).
- `rereadUnreadable` decodes payload-less records once per build only in the
  visible phase and only for `usage` and `session`
  (`SyncStore.swift:308–318`, `payloadReaderFormat` at `:299`). Staged rows a
  build stored without payload are copied into the visible phase unchanged
  when the head completes (`SyncStore.swift:552–561`).
- The index deletes request detail older than 400 days
  (`usage_remote_events`, retention at `SyncUsageIndex.swift:194`, deletion at
  `:248–257`), and the hour publisher deletes its own `usage_hour` parts at
  the same age (`SyncUsagePublisher.swift:136–147`). The probe's writer does
  the same (probe `src/vibebar_probe/v2/client.py:833–834`).
- The hour publisher skips a run when its `Input` (local ledger revision,
  changed hours, project rules, price revision, local cost revision) is
  unchanged (`SyncUsagePublisher.swift:54–60, 133`).
- Every device holds the roster history from version 1 (`SyncRosterPin.history`,
  `SyncRoster.swift:234–256`, stored in `rosters`, `SyncStore.swift:265–281`).

## 2. Goals and non-goals

### V1 goals

1. One statistics result per group. A designated full Mac (the projector)
   deduplicates every device's usage, prices what has no price, and publishes
   final daily statistics. Macs and iPhones show the same numbers for the
   same manifest, day label and scope.
2. A Linux machine that runs the v1 probe appears, on every new client, in
   the group's cost, tokens, trend, model breakdown and device list, while its
   probe keeps uploading over v1.
3. Writers that are already v2 devices count in the totals.
4. A user can move the projector to another full Mac by an explicit action,
   and the group keeps its history.
5. The handoff from a v1 probe to its v2 writer is recorded, confirmed by the
   user and applied as a bound by every reader. It never deletes data in V1,
   so a wrong or contested handoff hour loses nothing.
6. Unknown is never shown as zero: history not yet forwarded, unverifiable,
   withdrawn or waiting for a decision is marked as such.

### V1 non-goals

- No change to the roster wire format, the Relay, or the probe's upload path.
- No recomputation of a Mac's cost history from request detail.
- No automatic takeover or election, and no automatic recovery of lost or
  conflicting control records: rare partition and revocation cases end in one
  of three behaviours (§ 5, A12).
- Exact revision of history older than the retention window is not a V1
  capability. Request detail is promised for a rolling 400 days; each day's
  published records are frozen before its detail expires, and a later change
  to a frozen day is reported, not applied (§ 6 step 12).
- No deletion of forwarded history because of a handoff.
- No automatic successor writers, no change of importer and no gap filling
  from several importers.
- No session or transcript sharing from Linux, and no change to `request`.
- No double writing of derived results into old record kinds.

### P2 adds

- The probe's real switch to v2 at a future UTC hour H with a grace period,
  pairing-time approval that binds a writer to its v1 identity, and
  end-to-end completeness evidence from the probe's last v1 sequence to the
  forwarded history (a sealed coverage state).
- Deleting forwarded v1 facts at or after H, once that evidence exists.
- Grace-period reconciliation of v1 copies after H against v2 events.
- Successor writers: the probe's replay floor plus a check that the replayed
  range is covered, replacing V1's "needs recovery" state (§ 9.4).
- Changing a subject's importer and filling gaps from several importers.
- Revocation of the v1 identity after that evidence.

### Later

Regenerating frozen days and complete history sealing, automatic takeover,
price-table history distribution, compressing revoked inputs past the input
cap, session and transcript sharing from Linux.

## 3. Terms

| Term | Meaning |
| --- | --- |
| publisher | The device that owns and signs the head over a record (the verified envelope owner). |
| origin | Where the usage was first recorded: a Mac's ledger, a writer's logs, or a v1 producer (`via`). |
| subject | The logical device a figure belongs to, the unit of a device view. A full Mac or a writer that never ran v1 is its own subject (its roster UUID). A machine that began as a v1 producer is a subject with a derived id (§ 4.1) that stays the same after it moves to v2. |
| projector | The one full Mac whose claim is the current authority (§ 5). It publishes the manifest, the day records and the state records. |
| importer | The full Mac whose v1 ledger holds a producer's facts and forwards them, named in the legacy subject's `importer` field (§ 4.6, § 8). |
| unavailable owner | For one collection, an owner that is revoked and whose roster `last` names a `complete: false` head (§ 5, A6). Every reader treats its records in that collection as absent. Only `usage` can have one when every client follows this page, because every `usage-summary` commit is complete (§ 6 step 14). |
| adoption | A device's first acceptance of a manifest (A8): the single point at which anything that device shows changes (§ 7.1). |
| group view | The whole group's final result for a tool and day, `scope: "group"`. Read directly; never re-derived by adding device views. |
| device view | One subject viewed alone, before cross-device deduction (§ 6 step 11), `scope: "device"`. Device views are independent figures: two device views of one shared Cursor account each carry the account's full amount, so device views do not sum to the group view and are never drawn as shares of it. |
| custom selection | Any other set of devices, or a Mac whose own preferences exclude a device or early history. Computed on that Mac from its index (§ 7.1); viewers do not offer it in V1. It cannot be computed for final days. |
| final day | A day label the projector freezes two days before the earliest instant it can denote in any time zone reaches the index retention instant (§ 6 step 12). Its published group and device records are kept as they are from then on. |

For an ordinary Mac publisher, origin and subject are the same device. For
forwarded history they differ: the importer publishes, the v1 producer is the
origin, the Linux machine is the subject, and the projector computes.

## 4. Records

### 4.1 Common rules

- Every payload has integer `schema: 1`, a `kind` and an `id` equal to the
  record's real identifier (V2 § 6). On the wire it is canonical JSON
  (V2 § 3); examples here are pretty-printed.
- Times are integer Unix seconds in UTC. Days are `YYYY-MM-DD` and hours
  `YYYY-MM-DDTHH:00:00Z`, both validated as `SyncUsage.validDay` and the
  hour pattern in `SyncUsage.swift:89–109` do.
- `H(label, obj)` and `fields(…)` are V2 § 3's; `D(label, obj)` is unpadded
  base64url of `H(label, obj)`, 43 characters. Where a digest appears inside
  `fields(…)` it is that 43-character text.
- Token and micro amounts are integers in `0…10_000_000_000_000`, the bound of
  `SyncCostAuthority.limit` (`SyncCostAuthorityRules.swift:11`). Model names
  pass `SyncUsage.validModel` (at most 256 bytes, `SyncUsage.swift:21–27`).
- A reader ignores unknown fields.
- Record-level isolation. A record of a kind this page adds that fails
  validation is ignored on its own and never fails the head that carries it:
  its validator returns `nil` for any field error (the record is stored
  without payload and skipped by readers) instead of throwing. Today's
  behaviour is mixed: `usage_hour` and `usage_legacy` throw on a field error,
  which marks the owner's whole stream `incomplete`, while the cost-day and
  token-day validators already return `nil` (§ 1.7). Existing kinds keep
  their current behaviour.
- Unchanged payloads. The validators of the new kinds return the payload
  exactly as received when it is valid, never a trimmed or rebuilt copy,
  because the store keeps the validator's output (§ 1.7) and the digests below
  are computed over stored payloads.

Digests. Every hash this page defines, with its label; the protocol vectors
(§ 11, stage 1) cover each one.

| Name | Formula | Used in |
| --- | --- | --- |
| claim digest | `D("vibebar/v2/usage-summary-claim", claim)` | `previous_claim`, `authority_claim`, checkpoint `predecessor_claim` |
| manifest digest | `D("vibebar/v2/usage-summary-manifest", manifest)` | claim and checkpoint `predecessor_manifest` |
| day hash | `H("vibebar/v2/usage-summary-day", day)` | `summary_digest` |
| state hash | `H("vibebar/v2/usage-summary-state", state)` | `summary_digest` |
| `summary_digest` | unpadded base64url of SHA-256 over the concatenation, in ascending id order by UTF-8 bytes, of `fields(id, day or state hash as base64url)` for every `usage_summary_day` and `usage_summary_state` record of the result | manifest, checkpoint |
| `pricing_digest` | `D("vibebar/v2/usage-summary-pricing", table)`, table as in § 4.4 | manifest, checkpoint |
| subject revision digest | `D("vibebar/v2/usage-summary-subject", subject)` | `previous`, state `revision` |
| handoff record digest | `D("vibebar/v2/usage-summary-handoff", handoff)` | `resolves`, state `handoffs` |
| subject id | `"s-"` + unpadded base64url of SHA-256 over `"vibebar/v2/usage-subject"`, NUL, `fields(v1 workspace, v1 producer)` | legacy subjects |
| `lid` | unpadded base64url of SHA-256 over `"vibebar/v2/legacy-usage-id"`, NUL, `fields(v1 workspace, v1 producer, event_key)` (§ 8.2) | `usage_legacy_hour` |
| fact hash | `H("vibebar/v2/legacy-usage-fact", fact)`, the fact object as forwarded | `facts_digest` |
| `facts_digest` | unpadded base64url of SHA-256 over the concatenation, in ascending `lid` order, of `fields(lid, fact hash as base64url)` | coverage |
| `head_hash`, `marker_hash` | `H` of the named head, as V2 § 6 names a head | manifest, handoff, checkpoint |

UUIDs inside `fields` are lower-case text. Labels added by this page:
`vibebar/v2/usage-summary-claim`, `/usage-summary-manifest`,
`/usage-summary-day`, `/usage-summary-state`, `/usage-summary-pricing`,
`/usage-summary-subject`, `/usage-summary-handoff`, `/usage-subject`,
`/legacy-usage-id`, `/legacy-usage-fact`.

### 4.2 Collections and grants

| Kind | Collection | Written by | Read by |
| --- | --- | --- | --- |
| `usage_summary_authority` | `usage-summary` | the claiming full Mac | full, viewer |
| `usage_summary_checkpoint` | `usage-summary` | the claiming full Mac, with a takeover or restart claim | full, viewer |
| `usage_summary_manifest` | `usage-summary` | the projector | full, viewer |
| `usage_summary_day` | `usage-summary` | the projector | full, viewer |
| `usage_summary_state` | `usage-summary` | the projector | full, viewer |
| `usage_summary_subject` | `usage-summary` | the importer (legacy subjects) or the projector (writer subjects); later revisions per § 4.6 | full, viewer |
| `usage_summary_handoff` | `usage-summary` | the projector, on an explicit user decision | full, viewer |
| `usage_legacy_hour` | `usage` | the importer | full (viewers receive it, § 8.8) |
| `usage_legacy_coverage` | `usage` | the importer | full (viewers receive it, § 8.8) |

`usage-summary` is a new collection: full devices `rw`, viewers `r`, writers
nothing. It is added like `quota-forecast` was: listed at generation 1 in a
new roster version with packets for every full device, every viewer and
recovery (V2 § 4, § 4.1). The roster wire does not change. Every commit to
`usage-summary` is `complete: true` (§ 6 step 14; the kernel's default,
`DeviceSyncEngine.swift:905–906`), so a control record is visible as soon as
its commit is acknowledged and no publication ever holds one back.

Viewers hold `usage:r`, so they download, decrypt, validate and store every
`usage` record, forwarded history included: the store decodes a record before
any kind filter (`SyncStore.swift:515–524`), and `SyncStore.visiblePage`
filters by kind only when reading (`SyncStore.swift:673–700`). Viewers do not
index or show legacy facts; they read the projector's results instead.

Every `usage-summary` payload is at most 32 KiB, the existing viewer bound
for day records (`SyncCollection.usageDayPayloadLimit`,
`SyncCollection.swift:16–21`), so a viewer pages the collection with that
bound and never opens anything larger. `usage_legacy_hour` parts follow the
`usage_hour` part budget of 600 KiB (`SyncUsagePublisher.partBudget`,
`SyncUsagePublisher.swift:13`). All records stay within the protocol's
1 MiB record and 4 MiB commit limits (V2 § 6).

Prefix ownership in an importer's `usage` collection. Each prefix has one
maintainer, and a clean-up pass deletes only identifiers under its own
prefixes: hour identifiers (`-/…`) and `legacy/`, `cost/`, `tokens/` belong to
the hour publisher's existing passes (`SyncUsagePublisher.swift:338–341`);
`v1/` and `v1cov/` belong to the forwarder (§ 8).

### 4.3 `usage_summary_authority`

Identifier `authority/<epoch>/<publisher>`. A claim is never overwritten or
deleted. Because the epoch and publisher are in the identifier, a publisher
makes at most one claim per epoch.

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `epoch` | integer, 1 … 2^53 − 1 | 1 for a group's first claim; otherwise exactly the parent's epoch + 1 |
| `publisher` | lower-case UUID | Must equal the record owner |
| `previous_claim` | 43-char digest or `null` | `null` exactly when `epoch` is 1; otherwise the parent's claim digest |
| `predecessor_manifest` | 43-char digest or `null` | `takeover`: manifest digest of the parent publisher's last manifest under the parent claim that passes A8 on the claimant apart from its own A7 watermark (it need not have been accepted there); `null` only when that publisher published none. `restart`: the last manifest the claimant accepted from any authority, `null` if it accepted none. Always `null` for `initial` |
| `roster_version` | integer ≥ 1 | A roster version the claimant verified in which it is `full` and `active` |
| `reason` | `"initial"`, `"restart"` or `"takeover"` | `"initial"` and `"restart"` only with epoch 1; `"takeover"` only above it. `restart` is the recovery mode of A3: an epoch-1 claim made, on the user's confirmation, when evidence says the group had statistics before but no valid claim is visible |
| `created_at` | integer | The claimant's clock; display only, never compared |

Validation: owner equals `publisher`; the publisher's entry is `full` in the
reader's roster and `active` in `roster_version`; `roster_version` is not
above the reader's newest verified version; the parent rule above holds; a
`takeover` claim, and a `restart` claim whose `predecessor_manifest` is not
`null`, has a valid `usage_summary_checkpoint` at `checkpoint/<epoch>` from
the same owner (§ 4.10). A claim from a device revoked since then stays
valid (A6).

```json
{
  "schema": 1,
  "kind": "usage_summary_authority",
  "id": "authority/2/0b000000-0000-4000-8000-00000000000b",
  "epoch": 2,
  "publisher": "0b000000-0000-4000-8000-00000000000b",
  "previous_claim": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
  "predecessor_manifest": "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
  "roster_version": 12,
  "reason": "takeover",
  "created_at": 1797994900
}
```

### 4.4 `usage_summary_manifest`

Identifier `manifest`, one per publisher, replaced by the last commit of each
publication (§ 6 step 14). An earlier term's manifest therefore does not
survive the same Mac becoming projector again; the checkpoint (§ 4.10) keeps
what a later check needs.

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `authority_claim` | 43-char digest | Claim digest of the publisher's own claim this result belongs to |
| `projection_version` | integer ≥ 1 | Algorithm version. Raised for any change that alters numbers for the same inputs (dedup, account rules, normalisation, bucketing). Starts at 1 |
| `pricing_revision` | string, 1–128 bytes of `[A-Za-z0-9_-]` | `PricingResolver.activeRevision` used for every price the projector computed; same character rule as `SyncUsage.estimateCost` (`SyncUsage.swift:34–40`) |
| `pricing_digest` | 43-char digest | § 4.1 |
| `inputs` | array, at most 96 | One entry per input owner (below), sorted by `owner` |
| `inputs[].owner` | UUID | Device id |
| `inputs[].head` | integer ≥ 1 | The verified visible `usage` head number used |
| `inputs[].head_hash` | 43-char digest | `H` of that head (V2 § 6) |
| `inputs[].observed_through` | integer or `null` | The watermark, in Unix seconds, up to which the source itself confirmed it had scanned or imported; distinct from the source's newest event time, and never derived from event times. No V1 record states such a watermark, so V1 writes `null` for every input; a later source-published watermark fills it without a schema change. Freshness is judged from heads and roster state (§ 7.4), not from this field |
| `unrecoverable_through` | day label or `null` | Final days on or before this label have no record in this result, because a term began without a verified copy of them (§ 6 step 12). Readers show that range as unrecoverable, never as zero or as absent usage. `null` when no such range exists. Once set it is carried by every later manifest of the term and by a successor that inherits this result |
| `summary_digest` | 43-char digest | § 4.1, over every day and state record of this result |
| `day_count` | integer ≥ 0 | Number of `usage_summary_day` records in this result |
| `state_count` | integer ≥ 0 | Number of `usage_summary_state` records in this result |
| `generated_at` | integer | The projector's clock; display only |

Applied configuration. Each subject's selected revision, its time zone and
the handoff decisions applied to it are stated in the subject's state record
(§ 4.11), which `summary_digest` covers. A reader or a taking-over Mac reads
that stated set and verifies it with the digest; nothing ever searches for a
combination of records that reproduces a digest.

Input owners. `inputs` lists every device for which the projector holds a
verified visible `usage` head (V2 § 7), including an active device whose
collection was reset to zero records (`clearPublishedCollection` submits a
reset, `DeviceSyncRanges.swift:97–106`). Two kinds of owner are left out:
an unavailable owner (A6), and a revoked owner with no contribution, meaning
its visible `usage` state at its roster `last` holds no record of a kind the
projection reads (`usage_hour`, `usage_cost_day`, `usage_cost_coverage`,
`usage_token_day`, `usage_token_coverage`, `usage_legacy_hour`,
`usage_legacy_coverage`). Every reader can check both conditions, because a
revoked owner's `last` head is readable by every device that has drained
(V2 § 7).

The cap and size. 96 bounds the readable devices that contribute, active
plus revoked devices whose history is in the result; revoking a contributor
does not free its entry, so over a group's lifetime at most 96 devices can
contribute (compressing revoked inputs is open, § 13.2). A legacy subject
needs no entry: its importer's head covers it. An input entry is about
150 bytes of canonical JSON, so 96 inputs make about 15 KB, under 32 KiB; the
bound is enforced on the real encoding. A projector whose next manifest or
checkpoint would exceed either bound keeps the previous result, stops and
reports "Group too large for shared statistics" on that Mac (other readers
see the catching-up hint, § 7.4). Turning unified statistics on, approving a
device and taking over run the same check first and refuse with that message.
A protocol vector covers a manifest and a checkpoint at 96 inputs.

`pricing_digest` hashes this object (shape only; names stand for values):

```text
{"revision": "<pricing_revision>",
 "rows": [[provider, model, input, output, cache_read, cache_write,
           threshold, input_above, output_above, cache_read_above,
           cache_write_above, fast_ppm, ultrafast], ...]}
```

One row per `EffectiveModelPricingRow` of the resolved runtime table
(`EffectiveModelPricing.swift:6–20`): `provider` is the
`PricingProviderFamily` raw value, `model` the row's `normalizedKey` model
part (trimmed, lower case); every rate is USD per million tokens converted to
integer micro-USD per million tokens, rounded half to even; an absent rate or
threshold is `null`; `fast_ppm` is the fast multiplier in integer parts per
million or `null`; `ultrafast` is `null` or the same nine rate and threshold
values for that tier as an array. Rows are sorted by `provider`, then
`model`; `displayLabel` is excluded. Two Macs with the same resolved table
produce the same digest. The stage 1 vectors (§ 11) include a table and its
digest.

```json
{
  "schema": 1,
  "kind": "usage_summary_manifest",
  "id": "manifest",
  "authority_claim": "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC",
  "projection_version": 1,
  "pricing_revision": "2026-12-01-a",
  "pricing_digest": "DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD",
  "inputs": [
    {"owner": "0a000000-0000-4000-8000-00000000000a", "head": 913,
     "head_hash": "EEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE", "observed_through": null},
    {"owner": "0b000000-0000-4000-8000-00000000000b", "head": 402,
     "head_hash": "FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF", "observed_through": null}
  ],
  "unrecoverable_through": null,
  "summary_digest": "IIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIII",
  "day_count": 1840,
  "state_count": 1,
  "generated_at": 1797994900
}
```

### 4.5 `usage_summary_day`

Identifier `day/g/-/<tool>/<day>` for the group view and
`day/d/<subject>/<tool>/<day>` for a device view.

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `scope` | `"group"` or `"device"` | Must match the identifier |
| `subject` | `null` for group; otherwise a subject id | A roster UUID, or `s-` followed by 43 base64url characters |
| `tool` | ToolType raw value with `supportsTokenCost` | Cost tool, as in `usage_cost_day` |
| `day` | day label | Full devices: the publisher's civil-date label, unchanged. Writer and legacy facts: the subject's fixed time zone |
| `micros` | amount | USD micros |
| `tokens` | amount | Tokens on the cost-snapshot axis (the `usage_cost_day.tokens` axis plus priced writer and legacy tokens) |
| `ledger_tokens` | amount or `null` | Tokens on the request-ledger axis (`usage_token_day`). Decided per tool and day: `null` only when a full device in this record's scope has cost coverage (`usage_cost_coverage`) and a `usage_cost_day` row for this tool and day but no token coverage (§ 6 step 11). A device without cost coverage never nulls it, because its rows are not in the cost table either. Readers then show `tokens`, as the Mac does today (`CostUsageService.swift:88–90`) |
| `unpriced_tokens` | amount, ≤ `tokens` | Tokens counted with no price in the projector's table. Shown, never treated as free |
| `models` | array of at most 20 `[name, tokens, micros]` | Sorted by micros descending, then tokens descending, then name ascending by UTF-8 bytes; each row bounded by the day's totals, as in `usage_cost_day` |
| `models_truncated` | boolean | True when more models existed or a full device's own rows were already truncated; the remainder is unattributed |
| `sources` | array of distinct strings, ascending | Which contributions are in the figure: `full_snapshot`, `writer_hour`, `legacy_hour` |
| `partial` | boolean | True when a subject in this record's scope has an unknown contribution on this day: history not yet forwarded, a known gap, a failed coverage check, or a writer waiting for a link decision or held by a conflict (§ 6 step 11, § 8.7); always true when `final` is `"unavailable"`. A marking only on records for a tool and day on which that subject has usage; the unknown range itself is stated by the state record (§ 4.11) |
| `final` | `null`, `"frozen"`, `"regenerate"` or `"unavailable"` | `null`: not final, recomputed each run. `frozen`: final, carried exactly as published (§ 6 step 12). `regenerate`: final, and a later change would alter it; the amounts stay as frozen and `final_reason` says what changed. `unavailable`: final and including history whose sharing was withdrawn; amounts 0, `models` empty |
| `final_reason` | `null` or one of `"late"`, `"new_history"`, `"correction"`, `"scope_change"`, `"awaiting_link"`, `"withdrawn"` | `late` only with `frozen` (first computed after its detail could have begun to expire); `withdrawn` only with `unavailable`; the other four only with `regenerate`. Required for `regenerate` and `unavailable`, otherwise `null` or `late` |

Group totals are read from group records. A reader never adds device records
to get a group figure. A day with no usage in a scope and no unknown
contribution has no record. An unknown day always has a definite state
recoverable from the state record: the subject's `partial_from` and `gaps`
(§ 4.11) are authoritative for which days are unknown (§ 8.7 says which).
Partial is per day: where the subject itself has usage for a tool and day,
its device record and the group record for that tool and day are also
marked `partial: true`; no record is created for any other tool or day of
an unknown range, so there are no synthetic tool records and no zero-amount
partial records. Two reader rules follow:

- A reader does not judge group completeness from the group day record's
  `partial` flag alone; it also reads the state records of the subjects in
  scope. A group record can read `partial: false` on a day that a subject
  with no usage for that tool and day leaves unknown.
- A query range with no day records that intersects a state's unknown range
  reads as "no known usage yet, history incomplete", never as 0 tokens and
  $0.

Where the unknown range itself is unknown (history unknown, § 8.7), no day
can be marked; the subject's state record says so instead (§ 4.11). Days on
or before the manifest's `unrecoverable_through` have no record and are shown
as unrecoverable (§ 4.4).

The validator also checks that the sum of a day's inputs fits. Every
accumulation (`micros`, `tokens`, `ledger_tokens`, `unpriced_tokens` and
each model row) is checked; an overflow is a failure of the run that names
the overflowing record with the least id, and the projector publishes
nothing, keeps the previous result and reports it, like a size bound. The
`ledger_tokens` bound is not checked when it is `null`.

```json
{
  "schema": 1,
  "kind": "usage_summary_day",
  "id": "day/d/s-SSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSS/codex/2026-12-23",
  "scope": "device",
  "subject": "s-SSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSS",
  "tool": "codex",
  "day": "2026-12-23",
  "micros": 1284000,
  "tokens": 122000,
  "ledger_tokens": 122000,
  "unpriced_tokens": 2000,
  "models": [["gpt-example", 120000, 1284000], ["preview-example", 2000, 0]],
  "models_truncated": false,
  "sources": ["legacy_hour"],
  "partial": false,
  "final": null,
  "final_reason": null
}
```

### 4.6 `usage_summary_subject`

Logical-device configuration. Identifier `subject/<subject>/<revision>`.
Immutable; a change is a new revision written in the editor's own
`usage-summary`.

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `subject` | subject id | For a legacy subject, the subject id of § 4.1. For a writer subject, the writer's roster UUID |
| `revision` | integer ≥ 1 | 1, then exactly the parent's + 1 |
| `previous` | 43-char digest or `null` | `null` exactly for revision 1; otherwise the parent's subject revision digest (§ 4.1) |
| `origin` | `"legacy"` or `"writer"` | How the subject entered the group |
| `legacy` | `{"workspace", "producer"}` or `null` | The v1 identity (two UUIDs); required for `legacy`, `null` for `writer` |
| `importer` | lower-case UUID or `null` | The full Mac whose forwarded facts count for this subject (§ 6 step 2). Required for `legacy` and equal to the owner of revision 1; `null` for `writer`. No revision changes it in V1 |
| `writer` | UUID or `null` | For `writer`: the writer's roster UUID, required. For `legacy`: always `null`. The v1 → v2 binding lives only in handoff records (§ 4.7, § 9) |
| `name` | string, 1–256 bytes, no control characters | Label other devices show. The bound and character rule are the `device` record's name rule (`SyncUsage.swift:179–183`) |
| `time_zone` | IANA identifier, 1–64 bytes, accepted by `TimeZone(identifier:)` | Fixed accounting time zone, set by revision 1 |
| `sharing` | boolean | `true`: the importer consents to sharing this subject's history with the group. `false`: withdrawn (§ 8.8). Always `true` for a writer subject |
| `created_at` | integer | Display only |

Edits. Revision 1 of a legacy subject is written by its importer when the
user enables sharing (§ 8.1); revision 1 of a writer subject by the projector
(§ 6 step 3). Every later revision is written only on an explicit user action,
changes exactly one thing relative to its parent, and copies every other
field (`origin`, `legacy`, `importer`, `writer`, `time_zone` never change):

| Action | Change | Who may write it |
| --- | --- | --- |
| rename | `name` | legacy: the importer only; writer: any full Mac |
| withdraw | `sharing` `true` → `false` | any full Mac |
| restore | `sharing` `false` → `true`; its parent is the withdrawal it undoes, so `previous` names that withdrawal | the importer only |

A revision that breaks this table is invalid. A rename never restores
sharing, because it cannot change `sharing`. No revision is written
automatically after revision 1. Changing the importer is deferred to P2: the
field stays, and no reader falls back to another Mac's forwarded copy.

Selecting a revision. A reader first discards revisions whose owner is not a
full device, and skips the feeds of unavailable importers (A6). For one
revision digest, the copy of the lowest valid full owner is the record. A
revision's parent counts as known only when a valid copy of it published by
a full owner exists; a full owner's child whose parent exists only as a
copy from a non-full owner is an orphan, and its chain cannot be verified
(below). The reader then collects the valid revisions of a subject and
walks from the selected revision 1 through selected children; the last one
is the selected revision. Among children of one parent, a withdrawal wins over
every other child (the lowest owner UUID among withdrawals if several);
otherwise the lowest owner UUID wins. Losing children and their descendants
are ignored and shown on Macs as a subject conflict.

Sharing state on the importer. The importer persists the sharing state it
last acted on in its sync database. Once it has observed an effective
withdrawal it keeps sharing off, whatever the visible chain shows later, until
a restore written on the user's explicit action names that withdrawal. When
the chain cannot be verified (an observed withdrawal is no longer readable,
or a revision is an orphan as defined above), sharing is paused: the
importer does not forward and keeps its coverage `withdrawn`, the projector
counts none of the subject's legacy facts (`history: "withdrawn"`, reason
`sharing_paused`, § 4.11), and the importer asks the user.

Concurrent revision 1. Two Macs that each hold a producer in a v1 ledger
can both write revision 1. The winner is fixed once: when the subject first
enters a published result the projector takes the revision 1 with the lowest
owner UUID it holds and states that chain in the subject's state record
(§ 4.11); later results and successors keep it, so a late revision 1 never
replaces it and the time zone never changes. A Mac reader takes the chain the
accepted state record names, or the lowest owner UUID before adoption. The
losing chain is shown on Macs as a subject conflict; its owner's facts never
count, because the selected `importer` is another Mac, and that Mac stops
forwarding the producer and keeps its records until the user clears them.
```json
{
  "schema": 1,
  "kind": "usage_summary_subject",
  "id": "subject/s-SSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSS/1",
  "subject": "s-SSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSS",
  "revision": 1,
  "previous": null,
  "origin": "legacy",
  "legacy": {"workspace": "1f000000-0000-4000-8000-000000000001",
             "producer": "1e000000-0000-4000-8000-000000000002"},
  "importer": "0a000000-0000-4000-8000-00000000000a",
  "writer": null,
  "name": "Build server",
  "time_zone": "Asia/Shanghai",
  "sharing": true,
  "created_at": 1797994800
}
```

### 4.7 `usage_summary_handoff`

A user's decision about one writer's claim to replace one v1 producer, and
the only source of the binding between a legacy subject and its writer
(§ 9). Identifier `handoff/<via>/<writer>/<decision>`. Written only by the
projector, and only on an explicit user action on that Mac: confirm a link,
reject it, or resolve a conflict. Never overwritten or deleted. Other full
Macs show the pending decision and point to the statistics Mac (or offer Take
Over).

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `authority_claim` | 43-char digest | Claim digest of the claim the projector held when it wrote this record |
| `via` | UUID | The v1 producer id, as the writer's marker names it |
| `subject` | subject id | The legacy subject whose `legacy.producer` is `via` |
| `writer` | UUID | The writer whose `device` record carried the marker; matches the identifier |
| `binding` | `"bind"` or `"reject"` | `bind`: the writer is this machine from `hour` on. `reject`: the marker is not this machine; the writer counts as its own subject |
| `hour` | UTC hour | The marker's hour. For a `bind` this is H: v1 facts count for `t < H`, the writer for `t ≥ H` |
| `start` | UTC hour | The first hour this record's writer counts. Equals `hour` in V1 |
| `sequence` | integer ≥ 1 | 1 for the first writer of a producer. A record with `sequence` ≥ 2 (a successor writer) is valid and stored, but V1 never writes or applies one (§ 9.4) |
| `previous_writer` | UUID or `null` | `null` exactly when `sequence` is 1 |
| `decision` | integer ≥ 1 | 1 for a first decision. A resolution (§ 9.3) has exactly one more than the highest `decision` among the records it names |
| `resolves` | array of 2 … 16 handoff record digests, or empty | Empty exactly when `decision` is 1. A resolution lists every record that took part in the conflict, across all writers of the `via`, including the one whose decision it keeps |
| `marker_head` | integer ≥ 1 | The writer's `device` head number at which the marker was observed; a resolution copies it from the record it keeps |
| `marker_hash` | 43-char digest | `H` of that head; copied likewise |
| `recorded_at` | integer | Display only |

Validation, which does not depend on the selected claim chain: the owner is
the publisher of some claim that passes A1 (on any branch, revoked or not),
and `authority_claim` is the claim digest of one of that owner's valid
claims; `writer` matches the identifier; `sequence` 1 requires
`previous_writer: null` and `start` equal to `hour`. A resolution
(`decision` ≥ 2) is valid only when all of these hold:

1. every record it names is valid, has the same `via` and `sequence` 1, and
   at least two of them disagree on `binding`, `writer` or `hour`;
2. its `writer`, `binding`, `hour`, `start`, `marker_head` and `marker_hash`
   equal those of one record it names, so it never introduces a new H;
3. it does not name a record together with a resolution that already names
   that record, so records already superseded together cannot be used again
   to form a conflict.

A fixed H therefore changes only to the hour of a real, unresolved candidate.

```json
{
  "schema": 1,
  "kind": "usage_summary_handoff",
  "id": "handoff/1e000000-0000-4000-8000-000000000002/0c000000-0000-4000-8000-00000000000c/1",
  "authority_claim": "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC",
  "via": "1e000000-0000-4000-8000-000000000002",
  "subject": "s-SSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSS",
  "writer": "0c000000-0000-4000-8000-00000000000c",
  "binding": "bind",
  "hour": "2026-12-23T14:00:00Z",
  "start": "2026-12-23T14:00:00Z",
  "sequence": 1,
  "previous_writer": null,
  "decision": 1,
  "resolves": [],
  "marker_head": 37,
  "marker_hash": "JJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJJ",
  "recorded_at": 1797994900
}
```

### 4.8 `usage_legacy_hour`

Forwarded v1 facts, in the importer's `usage` collection. Identifier
`v1/<via>/<tool>/<YYYY-MM-DDTHH>/<part>`. The prefix is deliberately not
`legacy/`: the hour publisher deletes any receipt under `legacy/`, `cost/` or
`tokens/` that its aggregate pass did not produce
(`SyncUsagePublisher.swift:338–341`), and `legacy/` already names the older
`usage_legacy` day totals (`SyncUsage.swift:145`), which are unrelated.

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `subject` | legacy subject id | The subject this history belongs to |
| `via` | UUID | The v1 producer id |
| `tool` | `codex`, `claude`, `antigravity` or `grok` | The v1 tool vocabulary (`RemoteIngestPayload.swift:139`) |
| `hour` | UTC hour | Matches the identifier |
| `facts` | array | Sorted by `lid`; parts split at 600 KiB |
| `facts[].lid` | 43-char base64url | Legacy id (§ 8.2). Unique within the subject |
| `facts[].t` | integer in `[hour, hour + 3600)` | `occurred_at` |
| `facts[].m` | string ≤ 256 bytes passing `SyncUsage.validModel`, or `null` | Model. New forwarding bound: v1 bounds the model at 128 *characters* (`RemoteIngestPayload.swift:207`), which can exceed 256 bytes for multibyte names |
| `facts[].in`, `out`, `cr`, `cw`, `rs`, `tl` | integers 0 … 1,000,000,000 | Input, output, cache read, cache creation, reasoning, tool tokens. New forwarding bound, the index's event bound (`SyncUsageIndex.swift:546`); v1 accepts up to 2^53 − 1 |
| `facts[].total` | integer 0 … 1,000,000,000 or `null` | v1 `total_only`; when set every other count is 0, as v1 requires (`RemoteIngestPayload.swift:210–215`). Same new forwarding bound as the counts |
| `facts[].n` | integer 0 … 100,000,000 | `request_count`; the bound is the one `usage_legacy` rows use (`SyncUsageIndex.swift:521`) |
| `facts[].tier` | string 1–256 bytes, no control characters, or `null` | Service tier. New forwarding bound: v1 bounds it at 64 characters (`RemoteIngestPayload.swift:208`), at most 256 bytes in UTF-8, so every v1 tier fits |
| `facts[].acct` | string 1–64 bytes, no control characters | v1 `accounting`. New forwarding bound: v1 validation does not check `accounting` at all (`RemoteIngestPayload.swift:174–219`) |
| `facts[].p` | integer ≥ 1 | v1 parser version |
| `facts[].g` | integer ≥ 1 | v1 source generation |
| `facts[].ex` | `null` or `"context_size"` | Derived, never trusted: it must be `"context_size"` exactly when `tool` is `grok` and `total` is not `null`, and `null` otherwise. The validator recomputes it and treats a mismatch as a field error, so the record is ignored (§ 4.1) and the coverage check fails (§ 6 step 1) |

These are forwarding bounds chosen here, not v1 bounds (§ 1.6), and real v1
data can exceed them: a long multibyte model name, a count above 10^9, or an
unusual `accounting` value. A fact outside them is not forwarded; the
coverage record counts it under `excluded.out_of_bounds` and its hour
becomes a gap. Every ledger fact that is due (§ 8.3) is therefore either
forwarded or counted in `out_of_bounds`: per tool and hour, forwarded facts +
`excluded.out_of_bounds` = due ledger facts (§ 12.3 invariant 7).

```json
{
  "schema": 1,
  "kind": "usage_legacy_hour",
  "id": "v1/1e000000-0000-4000-8000-000000000002/codex/2026-12-23T03/0",
  "subject": "s-SSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSS",
  "via": "1e000000-0000-4000-8000-000000000002",
  "tool": "codex",
  "hour": "2026-12-23T03:00:00Z",
  "facts": [
    {"lid": "KKKKKKKKKKKKKKKKKKKKKKKKKKKKKKKKKKKKKKKKKKK", "t": 1797994815, "m": "gpt-example",
     "in": 100, "out": 50, "cr": 20, "cw": 0, "rs": 0, "tl": 0, "total": null, "n": 1,
     "tier": null, "acct": "metered", "p": 3, "g": 1, "ex": null}
  ]
}
```

### 4.9 `usage_legacy_coverage`

One per forwarded producer, in the importer's `usage` collection, written in
the same commit as every change to the facts it describes (§ 8.4).
Identifier `v1cov/<via>`.

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `subject`, `via` | as above | |
| `state` | `"backfilling"`, `"catching_up"`, `"complete"`, `"gap"`, `"withdrawn"` | § 8.7 |
| `first_sequence` | integer ≥ 1 or `null` | Lowest v1 batch sequence in the importer's ledger (`remote_imported_batches`); above 1 means earlier history is not held |
| `snapshot_sequence` | integer ≥ 0 or `null` | The ledger's `last_sequence` when the current backfill began (the first one, or the one after a restore, § 8.8) |
| `imported_through` | integer ≥ 0 or `null` | The `last_sequence` whose facts are all forwarded or excluded |
| `forwarded_through` | UTC hour or `null` | Defined from the ledger scan, not from forwarded facts. During `backfilling`: every due ledger fact with `t` before this hour is forwarded or counted as excluded; facts at or after it may not be forwarded yet. Backfill runs in hour order, so this advances with each commit, whether the hours examined held eligible facts, only `out_of_bounds` facts or none. `null` before the first commit. When the backfill finishes it is the hour after the newest due ledger fact examined (forwarded or excluded), or the hour after the forwarder's clock at that moment if the ledger held no due fact for this producer; afterwards it only moves forward, to the hour after the newest due fact forwarded or excluded |
| `pending` | array of at most 16 `{"from", "to"}` | Hour ranges (Unix seconds, `from` inclusive, `to` exclusive) in which the ledger holds new or corrected facts not yet forwarded, below `forwarded_through`. Adjacent ranges merge; past 16 entries the last widens to cover the rest. Empty when none |
| `first_t`, `last_t` | integers or `null` | Earliest and latest forwarded `t`; both `null` exactly when `fact_count` is 0 |
| `fact_count` | integer ≥ 0 | Facts currently forwarded for this producer, `context_size` facts included and `out_of_bounds` facts not (they are never forwarded). `fact_count + excluded.out_of_bounds` = the ledger's due facts for this producer, over the range the state covers (§ 8.7): in `complete`, every due fact up to `imported_through`; in `backfilling`, the due facts before `forwarded_through`; in `catching_up`, the same less the facts inside `pending`; in `gap`, the due facts the ledger holds outside the listed gaps; `withdrawn` claims none. V1 never deletes forwarded facts because of a handoff (§ 9.5), so no handoff term enters this identity |
| `facts_digest` | 43-char digest | § 4.1, over exactly the `fact_count` forwarded facts |
| `excluded` | `{"out_of_bounds": n}` | Ledger facts not forwarded. Classes decided from the facts themselves (`context_size`) or from a contract (`after_handoff`) are not counted here; the difference report computes them (§ 8.6) |
| `gaps` | array of at most 16 `{"from", "to", "reason"}` | Known missing ranges. `from` and `to` are Unix seconds, `from` inclusive and `to` exclusive; `from` is `null` only for `before_first_sequence` (start unknown), `to` is `null` only for an open-ended gap (`storage_limit` while forwarding is paused, § 8.5; `v1_stuck` while ongoing) or for a `before_first_sequence` gap whose end no held fact bounds. Reasons `before_first_sequence`, `out_of_bounds` (the hour of each excluded fact; adjacent hours merge, and past 16 entries the last entry widens to cover the rest), `v1_stuck`, `storage_limit` (§ 8.5) |
| `updated_at` | integer | Display only |

```json
{
  "schema": 1,
  "kind": "usage_legacy_coverage",
  "id": "v1cov/1e000000-0000-4000-8000-000000000002",
  "subject": "s-SSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSS",
  "via": "1e000000-0000-4000-8000-000000000002",
  "state": "complete",
  "first_sequence": 1,
  "snapshot_sequence": 5120,
  "imported_through": 5133,
  "forwarded_through": "2026-12-23T04:00:00Z",
  "pending": [],
  "first_t": 1766000000,
  "last_t": 1797994815,
  "fact_count": 48211,
  "facts_digest": "LLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLL",
  "excluded": {"out_of_bounds": 0},
  "gaps": [],
  "updated_at": 1797994900
}
```

### 4.10 `usage_summary_checkpoint`

An immutable record of what a new term was checked against, because the
predecessor's `manifest` is one overwritable record per publisher and does
not survive that Mac becoming projector again (A then B then A). Identifier
`checkpoint/<epoch>`, written by the claimant in the same commit as its
`takeover` claim at that epoch, or as its `restart` claim when that claim
names a `predecessor_manifest`, never overwritten or deleted. An `initial`
claim has none.

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `authority_claim` | 43-char digest | Claim digest of the claimant's own claim at this epoch |
| `predecessor_claim` | 43-char digest or `null` | `takeover`: the parent claim's digest (the claim's `previous_claim`). `restart`: the `authority_claim` of the predecessor manifest |
| `predecessor_manifest` | 43-char digest or `null` | Equals the claim's `predecessor_manifest` |
| `required_inputs` | array, at most 96, of `{"owner", "head", "head_hash"}` | The acceptance floor of this term (A4 (d), A8): per owner, the higher verified head of the predecessor manifest's input and the input of the last manifest this Mac accepted from any authority, with that head's hash; sorted by `owner`. Owners § 4.4 leaves out of `inputs` are left out |
| `predecessor_inputs` | array, at most 96, of `{"owner", "head", "head_hash"}` | The predecessor manifest's own inputs without `observed_through`, sorted by `owner`, kept for tracing; empty when `predecessor_manifest` is `null` |
| `projection_version`, `pricing_revision`, `pricing_digest` | as in § 4.4, or `null` | Copied from the predecessor manifest; `null` when it is `null` |
| `summary_digest`, `day_count`, `state_count` | as in § 4.4, or `null` | Copied from the predecessor manifest, so the claimant and every reader can verify the predecessor's day and state records the term inherits (§ 6 step 12) |
| `created_at` | integer | Display only |

Validation: owner equals the claim's publisher; the digests match the claim;
the array bounds hold; `required_inputs` dominates `predecessor_inputs` by
A7's rule (every predecessor owner present, unless § 4.4 leaves it out, with
a head at least as high and, at an equal head, the same hash); a reader that
holds the predecessor manifest with that digest checks that
`predecessor_inputs`, `summary_digest` and the counts equal it. At the bounds
the canonical encoding is about 22 KB (two arrays of 96 entries of about
110 bytes), under 32 KiB; the size check of § 4.4 covers it and a vector
covers the bound.

```json
{
  "schema": 1,
  "kind": "usage_summary_checkpoint",
  "id": "checkpoint/2",
  "authority_claim": "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC",
  "predecessor_claim": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
  "predecessor_manifest": "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
  "required_inputs": [
    {"owner": "0a000000-0000-4000-8000-00000000000a", "head": 930,
     "head_hash": "OOOOOOOOOOOOOOOOOOOOOOOOOOOOOOOOOOOOOOOOOOO"}
  ],
  "predecessor_inputs": [
    {"owner": "0a000000-0000-4000-8000-00000000000a", "head": 913,
     "head_hash": "EEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE"}
  ],
  "projection_version": 1,
  "pricing_revision": "2026-12-01-a",
  "pricing_digest": "DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD",
  "summary_digest": "IIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIII",
  "day_count": 1840,
  "state_count": 1,
  "created_at": 1797994900
}
```

### 4.11 `usage_summary_state`

Per-subject status and applied configuration, so that every reader, viewers
included, can say what a figure does not contain without reading legacy
kinds, and a successor can read what the result applied. Identifier
`state/<subject>`, one per legacy subject and per writer in the roster
(bound, unbound, held or waiting), written by the projector with each
publication and covered by `summary_digest` and `state_count`. A legacy
subject here is any subject with a selected revision, and also any subject
id that a readable coverage record names when no readable revision exists
for it (§ 6 step 2). Full devices have none; their health comes from device
state (V2 § 9). A state record carries no amount and nothing in it is added
to any figure: it explains the day records and states the configuration that
produced them.

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `subject` | subject id or writer UUID | Matches the identifier |
| `revision` | `[number, subject revision digest]` or `null` | The selected subject revision the result applied (§ 4.6); `null` for a writer with no subject record or a subject known only from coverage |
| `time_zone` | IANA identifier, 1–64 bytes, or `null` | The zone this subject's writer or legacy facts were bucketed in: its selected revision's `time_zone`, except that a writer bound by an effective contract and counted under its own UUID because its legacy subject's selected revision has `sharing: false` states the legacy subject's zone, so its day labels never move again (§ 6 step 11). `null` when the subject contributes nothing, a legacy subject with a selected revision included |
| `handoffs` | array of at most 16 handoff record digests, ascending | The handoff records whose decision this result applied for this subject: the applied set of § 9.3. Empty when none |
| `history` | `null` or one of `"complete"`, `"importing"`, `"gap"`, `"unknown"`, `"check_failed"`, `"withdrawn"` | Legacy subjects only (§ 8.7); `null` for a writer |
| `history_reason` | `null` or one of `"importer_unavailable"`, `"revision_missing"`, `"coverage_missing"`, `"not_started"` (for `unknown`), `"storage_limit"` (for a paused `importing`), `"importer_revoked"`, `"v1_stuck"`, `"out_of_bounds"` (for `gap`), `"sharing_paused"` (for `withdrawn`) | Why, the first that applies in this order; `null` otherwise. § 8.7 and § 4.6 define each. Readers show it without reading coverage or the roster |
| `earlier_missing` | boolean | True when the coverage has a `before_first_sequence` gap: history before the importer's first v1 sequence is not held and no day can be marked for it (§ 8.7) |
| `link` | one of `"none"`, `"own"`, `"waiting"`, `"bound"`, `"rejected"`, `"conflict"`, `"needs_recovery"`, `"confirm_again"` | § 9.2: `none` no marker; `own` a writer counted as its own subject; `waiting` a marker awaiting a decision; `confirm_again` a confirmed link whose record is no longer readable; the rest as named |
| `writers` | array of at most 8 UUIDs | The writers involved in `link` (the bound writer, or the competing ones) |
| `partial_from` | day label or `null` | First day, in the subject's zone, from which its contribution is unknown through the projector's current day; `null` if none |
| `gaps` | array of at most 16 `[first day, last day]` | Day ranges (inclusive) marked partial for this subject other than `partial_from` |
| `request_detail` | `"full"`, `"partial"` or `"none"` | Whether request lists and counts include this subject: `none` for legacy history only, `partial` for legacy history plus a bound writer, `full` for a writer |
| `forwarded_through` | UTC hour or `null` | Copied from the selected importer's coverage, for "Importing history through …" |

```json
{
  "schema": 1,
  "kind": "usage_summary_state",
  "id": "state/s-SSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSS",
  "subject": "s-SSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSS",
  "revision": [1, "MMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMM"],
  "time_zone": "Asia/Shanghai",
  "handoffs": ["NNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNN"],
  "history": "importing",
  "history_reason": null,
  "earlier_missing": false,
  "link": "bound",
  "writers": ["0c000000-0000-4000-8000-00000000000c"],
  "partial_from": "2026-11-02",
  "gaps": [],
  "request_detail": "partial",
  "forwarded_through": "2026-11-02T07:00:00Z"
}
```

## 5. Authority

A full device has broad trust; it can sign rosters. These rules stop
program faults, stale state, concurrent actions and leftovers of revoked
devices from producing wrong or flapping numbers. They do not defend against
a malicious full device.

Control records (claims, checkpoints, subject revisions, handoff records) are
relied on only once they are in a complete visible head: readers read only
visible records (`SyncStore.swift:620, 673–700`), and a writer counts its own
record only after the Relay acknowledged the commit that carries it. Every
`usage-summary` commit is complete (§ 6 step 14), so that is as soon as the
commit is acknowledged.

**A1. Claim validity.** A claim counts only if § 4.3's validation holds and
its owner is not unavailable in `usage-summary` (A6).
*Prevents:* a stray or forged record from a writer or viewer, or an
`Int64.max` epoch, from taking or freezing authority.

**A2. Chain selection.** A reader collects every valid claim from every
owner, revoked owners included. Epoch-1 claims are roots. Among roots, and
among children of one parent, first drop every claim whose publisher was
revoked at or before the `roster_version` that a sibling claim names (the
revocation version is the lowest roster version in which the entry is
revoked; every device holds the roster history, § 1.7); then the claim with
the lowest publisher UUID is selected. The reader walks from the selected root
through selected children; the last claim on that path is the current
authority. A claim whose parent is not visible is an orphan: ignored and
reported. Nothing branches automatically: the Mac that owns an orphan stops
publishing under it, and recovery is a manual takeover from the current tip
(A4), or the recovery mode of A3 when no valid claim is visible.
*Prevents:* readers disagreeing about the projector given the same records,
and a revoked projector's claim winning over a takeover that replaced it.

**A3. Creation and recovery mode.** When no valid claim is visible, a full Mac
writes epoch 1 only when the user turns unified statistics on there and the
Mac has drained (V2 § 7). It first weighs evidence that the group already had
statistics. Workspace evidence comes from signed data every drained device
holds: an owner unavailable in `usage-summary` (A6) whose roster `last` names
a `usage-summary` head numbered 1 or higher (a defence against a faulty
client; one that follows this page never leaves such an owner). Local
evidence only this Mac holds: it adopted a result before
(`usage_summary_adopted`, § 7.1). With neither, it writes an `initial` claim.
With either, it shows "Previous shared statistics are not available" and
writes a `restart` claim only after the user confirms. A restart runs in
recovery mode: it names the last manifest this Mac accepted, if any, with a
checkpoint built from its local copy (§ 4.10), so its results must dominate
those inputs for every reader (A8), and it computes what is recoverable and
shows the rest as unknown: final days it cannot inherit from a verified copy
are unrecoverable (§ 6 step 12), never recomputed or guessed. If a v1 probe
is selected for totals on some Mac, the app suggests that importer as the
first projector. *Residual:* a restart by a Mac that accepted nothing names
no predecessor; then only A7 protects readers that accepted the lost result.
*Prevents:* competing silent first results, and lost statistics replaced by
a fresh epoch 1 without anyone noticing.

**A4. Takeover.** Only an explicit user action on a full Mac writes a
successor claim. Before writing it the Mac (a) is `active` and `full`, (b)
has drained the feed, (c) holds the current authority's last manifest that
passes A8 apart from this Mac's own A7 watermark, or knows there is none, and
names it in `predecessor_manifest` (§ 4.3),
(d) has computed `required_inputs` (per owner, the higher verified head of
that manifest's input and of the last manifest this Mac accepted from any
authority) and holds a verified `usage` head at least as high for each, with
equal hashes at equal heads, owners § 4.4 leaves out aside; the same head
with different hashes in the two manifests stops the takeover as a conflict
(A12 (c)), (e) holds the same `pricing_digest`, or the user confirmed
repricing with this Mac's table after a difference report split by cause
(full devices' own snapshots, writer and legacy repricing, new or corrected
facts, deduplication and attribution), and (f) passes the size check of
§ 4.4. Until (d) holds the button reads "Catching up". The new claim is the
tip + 1, naming the tip, committed with its checkpoint (§ 4.10).
*Prevents:* a new projector replacing today's figures with last week's, a
Mac behind the result it already showed taking over, and silent repricing.

**A5. Concurrent claims.** Two claims on one parent resolve by A2. The losing
Mac stops publishing results, keeps its claim and shows the conflict; a new
authority's result is still subject to A7. *Residual:* two users in two
partitions can both take over; the result converges once both are online
(eventual convergence, not mutual exclusion).
*Prevents:* flapping between two results and regression to older data.

**A6. Revocation and unavailable owners.** A claim's validity is judged at
the roster version it names, so revoking its publisher neither voids it nor
revives an earlier epoch. A revoked authority can no longer publish (V2
§ 11); readers show its last accepted result as stopped and offer takeover.
A revoked owner is verified at exactly its roster `last` (V2 § 4), and the
Relay holds only an owner's newest state (V2 § 6), so every drained device
holds that signed head and its `complete` flag (`streams.verified`,
`SyncStore.swift:545`). If that head is complete, the owner's records in that
collection stay readable to every device, one that joins later included
(`SyncViewer.usageDays` and the Mac index already read revoked owners). If it
is `complete: false`, the owner is *unavailable* in that collection: every
reader treats all of its records there as absent, including ones it still
holds from an earlier head, because a later device can never obtain them.

This happens in `usage`, whose publisher uses `complete: false` commits
(§ 8.4): an unavailable owner's `usage` is not an input (§ 4.4), every reader
drops its contribution, and an unavailable importer leaves its subjects'
history unknown (`importer_unavailable`, § 8.7). It does not happen in
`usage-summary` for a client that follows this page: a revoked projector's
claims, checkpoints, revisions, decisions and records stay readable, and a
publication it left unfinished simply never matches its manifest (A8). An
owner that is unavailable there anyway is treated as absent, by A12.
*Prevents:* a removed Mac's high epoch blocking the group or letting an older
epoch return, and old and new readers deciding differently about one device.

**A7. Input watermark.** A reader accepts a manifest only if, for every input
of the last manifest it accepted (from any authority), the new manifest has
the same owner with a head at least as high, and with an equal head the same
`head_hash`. An owner may be absent from the new manifest only when it is
unavailable in `usage` (A6) or is revoked with no contribution (§ 4.4); the
reader shows the dropped owner as a diagnostic. Otherwise it keeps the
accepted result, marks it stale and shows "Waiting for the statistics Mac to
catch up".
*Prevents:* a takeover, a late branch or a restored old Mac moving figures
backwards, and two different states sharing one head number.

**A8. Manifest acceptance.** Besides A7, a manifest is accepted only when its
owner is the current authority, `authority_claim` is that claim's digest,
`day_count`, `state_count` and `summary_digest` match the owner's visible day
and state records, and the reader supports `projection_version` (a newer one
keeps the accepted result and asks the user to update). Under a `takeover`
claim, or a `restart` claim with a checkpoint, the manifest must also
dominate the checkpoint's `required_inputs` by A7's rule; every reader
applies this, including one that never saw the predecessor.

A mismatch is the normal state while a publication is in progress (§ 6
step 14): the reader keeps its last accepted result and shows "Updating
statistics", raising no corruption or sync error, and a device that has
accepted nothing shows "Waiting for statistics". Only when the authority's
`usage-summary` head stays unchanged and mismatched for 1,200 seconds of the
reader's connected time is the result marked stale ("The latest statistics
could not be verified"), because a finished publication ends with its
manifest. One undecodable day or state record (a validator returned `nil`)
fails closed this way. Macs also compare the configuration the state records
state (§ 4.11) with the records they hold and report a difference as a
diagnostic, without blocking display.
*Prevents:* half-published results, leftover records from an earlier
publication, unknown algorithms, and a takeover going backwards for a new
device.

**A9. Cold start.** A device with no accepted manifest accepts the first one
that passes A8; A7 has nothing to compare. If only a revoked authority's
result exists, it is shown as stopped; if none exists, "Waiting for
statistics", never zero.

**A10. Deposed publisher.** A Mac that is no longer the authority stops
publishing results at once, keeps its claims and checkpoints, never publishes
under its old claim again and offers Take Over. No path makes an old
authority the tip again without an explicit takeover: claims stay valid after
revocation (A6) and every `usage-summary` commit is complete, so a
successor's claim cannot vanish. Its old manifest, day and state records are
not removed automatically: once the successor's result has passed A8 on that
Mac, the user can remove them there, in complete commits that delete only
those records. It never resets `usage-summary`, because a reset deletes
everything below the base, claims included (V2 § 6).

**A11. Old clients.** Only a client that implements this page can claim or
take over. A 1.12.x Mac that revokes the projector leaves the authority
vacant; new clients show that and offer takeover (A6).

**A12. Exceptional states.** Rare partition and revocation cases end in one
of three behaviours; V1 has no other recovery path.

| Case | Behaviour |
| --- | --- |
| (a) New statistics not yet trusted: a manifest fails A7 or A8, the authority is vacant or revoked, a claim is an orphan | Keep the last accepted result and show it as updating, catching up or stale (§ 7.3); a device with none shows "Waiting for statistics" |
| (b) One source cannot be confirmed: an unavailable importer, a failed coverage check, a missing revision, an unreadable handoff decision, a coverage commit that could not be published | Mark that source unknown or partial; everything else continues |
| (c) A conflict over authority, sharing or handoff: competing claims, a subject revision conflict, a sharing chain that cannot be verified, a `via` in conflict (including decisions advanced on different claim branches), different hashes at one head during a takeover | Stop the affected publication or change and ask the user on a full Mac (on the statistics Mac for handoff decisions) |

## 6. Projection

The projector runs off the main actor, outside SwiftUI updates, and stops
while Cost Privacy Mode or demo mode is on (as the sync runtime does, see
`AGENTS.md`, "Device sync v2 Core"). It runs when an input head, a
`usage-summary` control record or the price table changes, or when a day
becomes final, at most once per 600 seconds (the device interval, V2 § 9)
except for the first publication and a takeover. Every step takes the same
`now` (the projector's clock at the snapshot), which the reference reconciler
receives as an input.

1. **Snapshot inputs.** In one read of the sync database take, for every
   owner, the verified visible `usage` head and hash, the roster, and the
   visible `usage-summary` claims, checkpoints, subject and handoff records,
   skipping unavailable owners (A6). The index already advances only by
   verified heads (`SyncUsageIndex.swift:365–460`); extend it with a
   `usage_legacy_facts` table fed from `usage_legacy_hour` and a
   `usage_legacy_coverage` table, cleared and rebuilt per owner and record
   key exactly as the other kinds are (`SyncUsageIndex.swift:372–403`).
   Raise `usageIndexFormat` (`SyncUsageIndex.swift:79`) so every owner is
   read again.

   Coverage check. For each importer and subject, at the same visible head,
   the projector recomputes the count and `facts_digest` of the decoded
   legacy facts and compares them with that owner's coverage record. On a
   match the facts become that subject's trusted set. On a mismatch (a part
   ignored as malformed, a wrong `ex`, a digest error) the importer's own
   usage still counts; the subject keeps its last trusted set and that set's
   coverage, so its history is treated as `catching_up` from the trusted
   coverage's `forwarded_through` and its state reads `check_failed`; no new
   `complete` state appears until a head verifies again. The diagnostic names
   the owner, the kind and the counts, never fact contents.

   The trusted set cannot be read back from the index or the sync store once
   a newer head is indexed: the index is rebuilt per owner and record key, and
   the store keeps only an owner's newest visible state. The projector
   therefore keeps it in its own table, `usage_legacy_trusted(importer,
   subject, head, head_hash, coverage, facts)`, in its sync database, not in
   the derived index. Each match replaces the row with the facts as decoded,
   sorted by `lid` in UTF-8 byte order when the set is built (the forwarded
   objects, which step 3 onwards need for H, bucketing and
   pricing) and the coverage payload. The table survives a deletion and
   rebuild of the derived index (§ 12.3) and is lost only with the sync
   database itself (leaving the group, a reset of this Mac's sync state). A
   projector that has no row for a subject whose current coverage does not
   verify (the row was lost, or a taking-over Mac never had one) has no
   trusted set: the subject's history is unknown with reason
   `coverage_missing` (§ 8.7) until a head verifies, and no day is marked.
2. **Validate and select.** Records that fail § 4 are ignored. Each subject's
   selected revision is found by § 4.6. Legacy facts count only from the
   device in the `importer` field of that revision; no other Mac's copy fills
   in for it in V1. Legacy facts of a subject whose selected revision has
   `sharing: false`, or whose sharing is paused (§ 4.6), are ignored. A
   readable coverage record whose subject has no selected revision at all is
   not counted either, but it is never dropped silently: the subject id it
   names joins the group scope as history unknown with reason
   `revision_missing`, with a state record, and the group total is labelled
   as missing that history (§ 7.3). Normally this lasts only until revision 1
   arrives: the importer writes it before its first forwarding commit
   (§ 8.1), but the two are in different collections and heads. Coverage from
   a Mac that is not the selected revision's `importer` (a losing concurrent
   revision 1, § 4.6) is ignored. Withdrawal drops only the legacy facts: a
   writer bound to that subject keeps counting its events from `start`, under
   the writer's own subject (step 11).
3. **Handoff bounds.** Classify every writer by § 9.2. A legacy fact of `via`
   counts only when `t < H` of its effective contract; a bound writer's event
   counts only when `t ≥` its record's `start`; a writer counted as its own
   subject because of an unlinked marker counts from its marker hour, and a
   rejected writer from its reject record's hour (§ 9.2); writers that are
   waiting, conflicting (other than a writer whose applied decision § 9.3
   keeps), need recovery or must be confirmed again are held and do not
   count, and their subjects get partial days (step 11). A writer's
   `usage` counts only once the projector has verified a `device` head for
   that writer: `device` and `usage` are separate heads, and the marker's
   ordering before v2 usage holds within the writer's feed, not across
   collections at a reader. No writer-subject record (§ 4.6) is created
   before this check. A writer bound by a contract but held because its
   `device` head is not verified yet is held from its contract's `start`,
   and the days from H of the legacy subject it is bound to are partial.
   Excluded counts go to the difference report.
4. **Exclude non-usage.** Each legacy fact is put in exactly one class, in
   this priority: `after_handoff` (`t ≥ H` of an effective contract),
   `out_of_bounds` (never forwarded; counted by the importer, § 4.9),
   `context_size` (recomputed from the fact: Grok with `total` set, never read
   from `ex`), `counted`. Only `counted` facts contribute. Legacy facts with
   `t > now` do not count yet, as the ledger's own totals skip them
   (`RemoteUsageLedger.swift:552`). Failed requests follow the existing rule:
   they carry no tokens or cost (`COALESCE(status,'')!='failed'`,
   `SyncCostAuthority.swift:89`). `usage_legacy` pre-sync day totals stay out
   of the group result, as they already are once a device has cost coverage
   (`docs/device-sync-collections.md` lines 395–398).
5. **Winners per axis.** For each scope (the group, a custom selection, or
   one subject for a device view) and each portable id among that scope's
   events that pass steps 2–4, three winners are chosen with V2 § 12's
   ranking (full's own, then source's own, then `via`; highest parser; lowest
   device; record id and position, the order `chooseWinners` uses,
   `SyncUsageIndex.swift:487–502`), each among a different candidate set.
   Failed copies are candidates on no axis.
   - Request winner: every copy in the scope. It decides request lists and
     counts only.
   - Cost winner: copies already in the cost baseline or priceable by the
     projector: a full copy whose device has `usage_cost_coverage` and a
     `usage_cost_days` row for that tool and its `source_day`, and every
     writer copy.
   - Ledger winner: copies already in the token baseline or countable by the
     projector: a full copy whose device has `usage_token_coverage` and a
     `usage_token_days` row for that tool and its `source_day`, and every
     writer copy.

   Candidates outside the scope never take part, so a custom selection that
   excludes the global winner decides among the selected devices, and the
   global `winner` column of the index is not used for totals. Legacy facts
   have no portable id; they never win or lose against events, and a copied
   log without ids counts twice, as V2 § 12 already states for `id: null`.
   Known limit: a v1 log copied to a Mac and scanned there by the Mac's own
   parser cannot be deduplicated against the forwarded legacy fact, because
   the fact carries a `lid`, not the log's native id (§ 8.2).
6. **Deduction.** On each axis separately, every copy that is counted on
   that axis and is not that axis's winner is removed once:
   - a full copy is subtracted from its own device's day row (its own
     `source_day`) with the existing formulas: tokens
     `fresh_input + output + cache_read + cache_creation`, micros
     `COALESCE(basis_cost, 0)`, one copy per device and id, the
     `ROW_NUMBER` rule and clamping at zero of `usage_cost_adjusted`
     (`SyncCostAuthority.swift:77–111`) and `usage_token_adjusted`
     (`SyncTokenAuthority.swift:23–45`), with models deducted the same way;
   - a writer copy that is not the winner is not added.

   An axis with no eligible candidate deducts nothing on that axis. The
   shared code gains scope-parameterised views beside the existing ones,
   which today's path keeps using unchanged. Full-device day rows come from
   `usage_cost_day` and `usage_token_day` as published; the Mac's cost history
   is never recomputed from detail.
7. **Account rules.** Group view: the account rules of
   `SyncCostAuthority.table(included, combineAccounts: true)`
   (`SyncCostAuthority.swift:130–226`), which pick Cursor account rows, the
   anonymous-copy rule and the `gx-*` dashboard remainder, applied to the
   step-6 baseline. When computing the remainder, the tokens of counted
   writer and legacy Grok facts are added, per UTC day of `t`, to `covered`
   before the remainder is computed (`covered` and `remainder`,
   `SyncCostAuthority.swift:209–221`), as the standalone path already
   deducts v1 probes (§ 1.6); a writer or legacy Grok request under the same
   xAI account is otherwise counted once as dashboard remainder and once as
   usage. Device view of a full device: the same account rules for that one
   device with `combineAccounts: false`, its Cursor rows combined by
   `SyncCostAuthority.combine` (`SyncCostAuthority.swift:305–334`), but read
   from the unadjusted `usage_cost_days` / `usage_token_days` rather than
   from `usage_cost_adjusted` (which `table` reads today,
   `SyncCostAuthority.swift:135–137`); the shared code gains a source
   parameter for this. The account split is the one `contribution` already
   makes (`SyncCostAuthority.swift:272–279`). Writers and legacy subjects
   publish no account-wide tools (V2 § 12; `SyncUsage.swift:141`).
8. **Pricing.** A writer event with a reported `cost` uses it. Otherwise the
   projector prices it with `UsageEventLedger.syncCostMicros`
   (`UsageEventLedger.swift:3175`), the function the hour publisher uses for
   archived parts (`SyncUsagePublisher.swift:429–435`), at the active price
   table. A legacy fact is priced with the `CostUsagePricing` call per tool
   that `RemoteUsageLedger.costUSD` makes (`RemoteUsageLedger.swift:709–747`),
   including the AntiGravity output rule (`:698–706`), moved into a shared
   function that returns `nil` instead of `0` for an unknown model, then
   converted with `SyncCostAuthority.micros`. A legacy fact's tokens are
   `tokenTotal` (`RemoteUsageLedger.swift:691–696`). The pricing functions
   read the active table, so the calculator checks the pricing revision at
   entry and again after the last priced amount; if it moved, the run fails
   with a pricing mismatch and publishes nothing. A true one-shot price
   snapshot needs the pricing functions to accept a table (§ 13.2).
9. **Unpriced tokens.** A priced-by-projector fact with no price adds its
   tokens to `tokens`, `ledger_tokens` and `unpriced_tokens`, and 0 to
   `micros`. A non-Grok `total` fact is always unpriced.
10. **Day bucketing.** Full-device rows keep their labels. A writer event or
    legacy fact: test H on the UTC timestamp first (step 3), then convert the
    timestamp to the subject's `time_zone` and take `YYYY-MM-DD`. The day of
    H can hold both v1 and v2 usage; ownership is decided by the timestamp,
    never by the day label.
11. **Output.** Per tool and day: the group record is the step-7 table plus
    every writer and legacy contribution counted after steps 3–6 in the
    group scope. Group `ledger_tokens` is the sum of the full devices'
    ledger-axis day rows after step 6 plus the writer tokens counted on the
    ledger axis plus legacy tokens. It is `null` for that tool and day only
    when a full device in the group scope has cost coverage and a
    `usage_cost_day` row for that tool and day but no token coverage. The
    shared code computes it this way instead of calling
    `SyncTokenAuthority.days(included)` unchanged: `days` returns `nil` for
    every day as soon as any included device lacks token coverage
    (`SyncTokenAuthority.swift:67–68`), and the group scope includes revoked
    pre-coverage Macs and newly paired Macs forever, which would null the
    ledger axis for the whole group permanently.

    Device records show one subject viewed alone, before cross-device
    deduction: a full device's record comes from its unadjusted
    `usage_cost_days` / `usage_token_days` (step 7), with `ledger_tokens`
    `null` when that device has cost coverage but lacks token coverage; a
    writer subject's record holds every event inside its bounds, the best
    copy per portable id within that subject, whether or not another device
    won it; a legacy subject's record holds its counted legacy facts plus,
    when a contract exists, its bound writer's events from `start`, so its
    device view joins both halves. For writer and legacy records
    `ledger_tokens` equals `tokens`. A device view therefore shows what that
    device logged, and device views do not sum to the group view (§ 3).

    Models merge by name, a model's identity being the UTF-8 byte sequence
    of its name; the top 20 by § 4.5's order are kept and
    `models_truncated` is set when any were dropped or a full row set was
    already capped at 20.

    The group scope is every subject: every full device and every writer the
    roster lists that is not bound by an effective contract, revoked ones
    included and unavailable ones excluded, every legacy subject whose
    selected revision has `sharing: true`, with full history, and every
    subject known only from a coverage record (step 2), with no contribution
    and history unknown; such a subject's state record has `revision` and
    `time_zone` `null`. Writers bound by a contract are not separate subjects
    in the group scope; their counted events enter once, through the legacy
    subject. When the legacy subject's selected revision has `sharing: false`,
    its legacy facts leave the result, and the bound writer's events from
    `start` count under the writer's own subject (its roster UUID), bucketed
    in the legacy subject's `time_zone`, which the writer's state record
    states (§ 4.11): they are v2 usage, not the history the user withdrew. The
    legacy zone is used rather than the writer's own revision-1 zone, so
    labels already published under the binding do not move. Local
    preferences (`excludedCostDevices`, `excludedLegacyDevices`,
    `DeviceSyncPreferences.swift:7–8`) do not change the group scope.

    Partial days: for each subject whose contribution is unknown on some
    days (§ 8.7 for legacy history; § 9.2 for held writers), the state
    record's `partial_from` and `gaps` state the unknown range; that is the
    authoritative statement. Partial is per day: only for a tool and day on
    which the subject itself has usage does the projector mark the subject's
    device record and the group record for that tool and day
    `partial: true`. It writes no zero-amount partial record for any other
    day or tool of an unknown range (for example a subject still backfilling
    with no fact forwarded yet): that subject has a state record carrying
    the range and no day record, and another device's complete record on the
    same day keeps `partial: false` in its device scope (§ 4.5's reader
    rules).
12. **Final days.** Let R be the index retention instant, the start of the
    current UTC hour minus 400 days (`SyncUsageIndex.swift:194`); the index
    deletes request detail with `ts < R` (`:248–257`). The earliest instant a
    day label D can denote is D 00:00 in UTC+14, 10:00 UTC on the day before
    D. A day label is final once R ≥ that instant − 48 h, so it is frozen
    while all of its detail, in every zone, is still in the index.

    Freezing. On the run in which a day becomes final the projector computes
    its group and device records one last time and publishes them with
    `final: "frozen"`; every later result carries them byte for byte, apart
    from the markings below. If that run comes late (the Mac was off for more
    than two days), detail may be gone because publishers delete their own
    `usage_hour` parts at the same age (§ 1.7): the projector freezes the
    records it last published, or inherited, for that day unchanged, and only
    a day with no such record (a first claim over old history) is computed
    from what remains and frozen with `final_reason: "late"`. On the
    projector Mac the index's retention instant is the earlier of R and the
    earliest instant of the oldest day label not yet frozen, so its own index
    never expires detail first; other Macs keep today's retention.

    The freezing unit is a record id. Freezing applies to the
    `usage_summary_day` record ids that exist when the day becomes final. A
    frozen record does not stop a record with another scope or subject that
    did not exist before from being generated for the same day: the new
    record follows the first-finalisation rules above (frozen, or frozen
    with `late` when its detail may be gone), and the existing frozen
    records keep their amounts, tokens and models. `unrecoverable_through`
    still wins: no first generation fills a day on or before it. A newly
    created device record is never a reason to recompute an existing frozen
    group record, after a takeover as well.

    Later changes are reported, not applied. For each frozen record the
    projector keeps a fingerprint of what it was computed from: per full
    device a digest of its raw rows for that tool and day, per legacy
    subject the `lid` and fact hash of each counted fact, the counted
    writers, the applied handoff records, and a scope snapshot reference.
    The scope snapshot is the sorted ids of the full devices that are not
    unavailable and of the legacy subjects whose selected revision has
    sharing on at freeze. A subject known only from a coverage record, with
    no revision yet, or one whose sharing is paused or withdrawn, is not a
    member, so sharing turned on after the freeze reads as `scope_change`.
    Writers are not listed; the counted-writers part of the fingerprint
    covers them. The fingerprint holds only
    its digest (taken over an object holding the list, never over a bare
    array, § 11), and the calculator returns the snapshots (digest → member
    ids) once, beside the fingerprints, rather than a member list per frozen
    day. Fingerprints and snapshots are local evidence, kept beside the
    result the projector holds and passed back in its reference input; no
    record of § 4 carries them. When, after the freeze, an indexed input that
    falls on a frozen day changes, the projector compares it with the
    fingerprint and sets `final: "regenerate"` on the group record and the
    affected subject's device records, changing nothing else, with:

    A frozen record carried over from a predecessor has no fingerprint on
    the new projector (fingerprints are local). Its baseline is the inputs
    and snapshot of the first run after the takeover: changes that landed
    between the freeze and the takeover are not reported, later ones are.
    A stored fingerprint with no snapshot, or one whose snapshot does not
    hash back to its digest, treats no contributor as a member.

    - `scope_change`: a legacy subject or full device that was not a member
      of the scope snapshot now contributes, a member leaves the scope, a
      writer's counted events enter or leave, or a handoff decision covering
      that day changes. Both directions are compared: a counted writer or
      applied handoff record that is new, and one that has departed. A
      writer has departed only when it is gone from the roster, unavailable
      or held; a handoff record has departed when it is in no current
      applied set. Ordinary detail expiry is not a departure, and neither is
      a writer that only moved subject;
    - `new_history`: a subject that was already a member of the scope
      snapshot gets its first facts for that day later (a forwarded legacy
      fact that appears);
    - `correction`: changed rows of a device already in the fingerprint, a
      changed forwarded legacy fact, or a member's fact moved off the frozen
      day.

    Two exceptions:

    - Withdrawal (§ 8.8). A frozen figure that includes withdrawn legacy
      history is not shown as current, and V1 does not split one: the
      withdrawn subject's frozen device records that list `legacy_hour`, and
      the group records of the same tool and day, become
      `final: "unavailable"` with reason `withdrawn`, zero amounts, no models
      and `partial: true`. The check covers records already final and
      records that become final in this run from the reference result (a
      late freeze, and the first run after a takeover).
    - Waiting writers (§ 9.2). A frozen day that counts a writer's usage
      keeps that snapshot while the writer waits for a link decision and is
      never combined with newly forwarded legacy facts for the same hours;
      its group record and the subject's device records are marked
      `regenerate` with `awaiting_link`, which becomes `scope_change` after
      the decision.

    Inheritance. A projector that begins a term (a takeover or a restart)
    carries the final days and `unrecoverable_through` of the result it took
    over unchanged, from its locally stored copy of the result it accepted
    (§ 7.1) when that copy's manifest digest equals the checkpoint's
    `predecessor_manifest`, otherwise from the predecessor's day and state
    records when they verify against the checkpoint's `summary_digest`,
    `day_count` and `state_count`. A newer result this Mac accepted from an
    earlier authority only raises `required_inputs` (§ 4.10); it is not
    inherited. A day that became final before the term began but is not
    final in the inherited result (the predecessor was off across its freeze
    point) is frozen from its inherited record unchanged, as if this Mac had
    published it, without `late`. With neither the copy nor verifying
    records, the projector does not guess which days existed: it publishes no
    record for any day already final when its term began and sets
    `unrecoverable_through` to the last such day. Days that become final
    later are frozen as above.

    Custom selections cannot be computed for final days; from the same
    threshold they are labelled "Cannot be computed for this selection:
    request detail expired", never shown as zero.
13. **States.** For every legacy subject and every writer the projector
    writes a `usage_summary_state` (§ 4.11) from steps 1–3 and § 8.7,
    including the configuration it applied: the selected revision, the zone
    and the applied handoff records.
14. **Publish.** Compare each record with what the projector last published
    and send only changes and deletions, in batches within the publisher's
    2 MiB budget (`SyncUsagePublisher.swift:14`), every commit
    `complete: true`, with the manifest in the last commit. A result takes
    effect only when the manifest written last matches the visible day and
    state set (A8); until then readers keep their last accepted result and
    show "Updating statistics". One projector runs one publication at a time
    and persists its confirmed progress (the result being published and the
    records acknowledged so far) in its sync database, so after a restart it
    continues that publication, or replans from the acknowledged state when
    its inputs changed. Control records go in their own commits between
    batches, so a publication never holds one back.

    On a definite `507` (§ 8.5) the projector stops publishing, keeps what was
    acknowledged and reports "Shared statistics could not be saved: shared
    storage is full" on this Mac (§ 7.4). It writes no further result until
    the user resumes after space is available, then replans from the
    acknowledged state. Readers keep their last accepted result, and its
    staleness follows A8. A control record that is refused too makes the user
    action that wanted it report the same message.

The reference reconciler (§ 12.1) implements steps 2–13 independently.

## 7. Readers

### 7.1 Mac

Reads, through the kernel's `SyncUsageSummary` reader: claims, checkpoints
and subject revisions from every owner, paged by kind; handoff records from
the publisher of any valid claim; and the manifest, day and state records only
from the current authority. Request lists, the activity slots and the
quota-forecast activity keep reading request detail from
`usage_remote_events`; legacy facts are not listed as requests in V1, and a
subject whose state says `request_detail` is `none` or `partial` is labelled
"No request detail for imported history" instead of showing zero requests.

Adoption is the one activation point:

1. Until this Mac accepts a first manifest it changes nothing a user sees: it
   keeps today's path (`publishedDeviceTotal` from
   `SyncCostAuthority.contribution`), request lists and standalone figures,
   while handoff parsing, the new index tables and reconciliation run in the
   background.
2. On the first accepted manifest it records adoption in sync-store metadata
   (`usage_summary_adopted`, the workspace id; local evidence for A3) and
   switches everything at once: the Overview total and peaks, device cards
   (`deviceSyncOverview`), Usage and MCP `usage.summary` day totals, MCP cost
   readers that use the adjusted projection today
   (`docs/device-sync-collections.md` lines 423–433), the handoff bounds in
   request lists, and the cut of the old local path at H (§ 9.5), so a bound
   machine's v1 copy is cut in the same step that starts counting its writer.
   Group figures come from group records, device cards from device records,
   subject labels and history completeness from state records (§ 4.5's
   reader rules). The last accepted manifest, day and state payloads live in
   the kernel store, so a relaunch shows them before the network answers.
3. After adoption it never falls back automatically: whatever goes wrong, it
   keeps the last accepted result as A12 (a) says. Leaving the group clears
   adoption.
4. A custom selection is computed on this Mac from its index with the shared
   code of § 6 and labelled as computed here; final days cannot be computed
   for it (§ 6 step 12). A Mac whose preferences exclude a device or a
   device's early history treats its all-devices view as a custom selection.
5. Surfaces that read local evidence today stay local: the mini window, menu
   bar, reset forecast, E-ink, local MCP `cost.snapshot` and `cost.history`
   (`docs/device-sync-collections.md` lines 450–457).
6. Withdrawal seen before republication: when the selected revision of a
   subject has `sharing: false` (or its sharing is paused, § 4.6) but the
   accepted state record does not say `withdrawn`, the subject's device view
   and the group result show "Awaiting republication after sharing was turned
   off" instead of the old Linux numbers; the group total cannot be fixed by
   subtracting the device view, which is deduplicated differently. After a
   restore, the reverse: "Importing history" and "Awaiting republication
   after sharing was turned on" until a manifest carries the subject again.

Device cards. One logical device shows one card. A legacy subject and the
writer its state record lists under `link: "bound"` are one card, named from
the subject record: the legacy subject's device records plus, for days on
which the writer counted as its own device before the link, the writer's own
device records (§ 9.2), labelled "counted before the link". They cover
disjoint time (legacy history before H, the writer from H), so the card adds
them; group figures still come only from group records. An unbound, waiting,
rejected or conflicting writer keeps its own card.

### 7.2 iPhone

Reads the same records through `SyncViewer.usageSummary()` with the same
owner rules, each kind paged within 32 KiB (§ 4.2), and keeps no request
index and no price table. Before adoption it uses `SyncViewer.usageDays()` as
today; the first accepted manifest switches it, and adoption and the last
accepted result live in the kernel store. Totals, trend, heatmap, tool and
model lists come from group records, completeness from state records by
§ 4.5's reader rules; the device list comes from device records, one card
per logical device by § 7.1, labelled per device and not as shares of the
total (`UsageReport.swift:177–188` computes `byDevice`
fractions of the range total today and must change). Subject names come from
subject records, statuses from state records, and § 7.1 item 6 applies.
Widgets keep reading the snapshot; a subject name in a widget is
privacy-sensitive like other device and project names.

### 7.3 States shown

Four things are shown separately: when the statistics were generated
("Updated <time>", from `generated_at`); whether they are updating or catching
up (§ 7.4, hints, not completeness claims); source health (from device state,
V2 § 9); and history completeness (state records and `final` markings).
Completeness comes from the state records' unknown ranges (`partial_from`,
`gaps`), not from a group day record's `partial` flag alone, and a range with
no day records that intersects an unknown range reads "No known usage yet:
history incomplete", never 0 tokens and $0 (§ 4.5). Device views are independent per-device figures, never drawn as parts of a
whole. The iPhone shows the same text from the same records, except that
actions (turn on, take over, confirm, resolve) exist only on Macs and the two
reasons only the statistics Mac knows ("storage full", "group too large").

| State | What is shown |
| --- | --- |
| No claim yet | Today's figures; on a full Mac an offer to turn unified statistics on |
| Waiting for statistics (A8, A9) | Today's figures, "Preparing shared statistics" |
| Previous statistics not available (A3) | Today's figures; on a full Mac the recovery-mode offer with its confirmation |
| Accepted, current | Unified figures, "Updated <time>" |
| Updating (A8) | Last accepted figures, "Updating statistics" |
| Catching up | Unified figures, "Catching up with newer device data" |
| Stale | Last accepted figures, "Not updated since <time>" and why: statistics Mac offline or revoked, a newer manifest rejected (waiting for inputs, could not be verified, newer format); on the statistics Mac also storage full or group too large |
| History importing | "Importing history through <forwarded_through>"; unknown days from the state record, their day records partial where a tool is known; with `storage_limit`, "History sharing paused: shared storage is full" |
| History gap | "History incomplete" with the state record's ranges and the reason; day records in those ranges partial where a tool is known |
| Earlier history missing | "History before <first import> is not held by the importing Mac"; no day marked |
| History unknown | "History not available yet" with the reason (`not_started`, `coverage_missing`, `importer_unavailable`, `revision_missing`); no day marked; the group total labelled "Does not include all history of <name>" |
| History check failed | "History could not be verified"; last trusted history kept, later days partial |
| Sharing paused | "History sharing paused: confirm on <importer>" |
| Awaiting republication | § 7.1 item 6 |
| Final day | `frozen`: "Request detail expired"; with `late` also "May be inexact" |
| Later change not included | `regenerate`: figures kept, "Frozen: a later change is not included" and the reason |
| Unavailable day | `unavailable`: "Unavailable: includes history whose sharing was turned off", never zero |
| Unrecoverable history | Through `unrecoverable_through`: "History before <day> could not be recovered" |
| Waiting to be linked | Writer held; "<writer> says it replaced <machine> from <H>: confirm on the statistics Mac" |
| Confirm again | Writer held; "A confirmed link can no longer be read: confirm it again on the statistics Mac" |
| Move conflict | The competing writers or hours; on the statistics Mac, Resolve when `v` is in conflict (§ 9.3), otherwise Confirm or Reject for the held writer (§ 9.2) |
| Needs recovery | A new writer names a machine whose bound writer was revoked; its usage held (§ 9.4) |
| Group too large | On the projector and on a new client's size check (§ 4.4); elsewhere stale or catching up |
| Authority conflict | The competing Macs and a Resolve action (a takeover from the chosen Mac) |

### 7.4 Freshness

A result is stale when the authority is revoked or not `current` (V2 § 9),
or when the reader has rejected a newer manifest (A7, A8). On the projector
Mac it is also stale when that Mac reports storage full or group too large;
no record carries those, so other devices see their effect: inputs move ahead
(the catching-up hint) or the authority's head stops mid-publication (stale
after 1,200 seconds, A8).

Updating is A8's hint: it shows while the authority's manifest does not match
its visible records. Catching up is separate: for an input owner, a timer
starts when the reader first verifies a `usage` head newer than the one the
accepted manifest names, and runs only while the reader is connected. The
hint shows once any timer passes 1,200 seconds (twice the device interval)
and clears only when a manifest is accepted whose input head for every owner
with a running timer is at least the head that started that timer. A busy
group therefore does not flap: each accepted manifest that covers the heads
seen before it resets the timers. Neither hint proves the history complete;
the state records say that.

## 8. History forwarding

### 8.1 Who forwards

The importer: the full Mac whose `RemoteUsageLedger` holds the producer and
on which the user enabled history sharing for it. Enabling writes the
subject's revision 1 (§ 4.6) with this Mac's current time zone and the v1
machine's alias as `name`, which the user can edit before confirming, and
`importer` set to this Mac. Only that Mac forwards that producer, for as long
as it is the selected revision's `importer` and its sharing state is on
(§ 4.6); V1 has no action that changes the importer. A revoked importer's
records stay as its roster `last` left them (readable when that head is
complete, absent when it is not, A6). Another Mac that holds a later v1
ledger for the same producer (after a v1 Core rotation) cannot take over
forwarding in V1; it shows that the producer is already shared by the
importer. A newly installed or re-paired Mac never forwards on its own:
forwarding starts only from the user's switch on that Mac.

Forwarding runs inside `SyncUsagePublisher.publish`, after the hour parts and
before the aggregate records, sharing its batches. It must: the importer's
`usage` collection has one head stream, and the publisher hides an upgrade or
a rules change behind `complete: false` commits
(`SyncUsagePublisher.swift:297–317, 336–354`); a separate component committing
`complete: true` in between would expose a half-built state. § 8.4 says which
commits are complete.

Wake-up. The publisher's `Input` (`SyncUsagePublisher.swift:54–60`) and its
early return (`:133`) gain:

- the v1 ledger revision, a new counter `RemoteUsageLedger` raises in
  `importBatch` and `noteSupersededBatch` (`RemoteUsageLedger.swift:158,
  325`), since every fact change arrives through a batch;
- the set of subjects with sharing on for which this Mac is the importer,
  with their selected revision digests;
- the digests of the effective handoff records for those subjects (they
  change the difference report and the state shown);
- whether a backfill or catch-up is unfinished (coverage `backfilling` or
  `catching_up`, non-empty `pending`, or unconfirmed journal rows, § 8.4);
- the storage recovery state (forwarding paused by `507`, and whether the
  user asked to resume, § 8.5);
- the next due time: the earliest `t` among ledger facts of a shared
  producer that are not due yet (§ 8.3). It is not compared for equality like
  the other terms; a run whose `now` has reached it never returns early, so a
  fact dated ahead of the forwarder's clock is forwarded on the first run
  after it becomes due, even when nothing else changed.

An importer with no local usage of its own therefore still publishes when
Linux data arrives.

### 8.2 Legacy id

`lid` is defined in § 4.1, with the two UUIDs in lower case. The label
differs from the portable id's `vibebar/v2/usage-id`
(`SyncUsage.swift:75–83`), and a legacy id is never written into
`events[].id`: it cannot match an id a parser derives from a log's native
request id, and putting it there would break V2 § 12's identity rule.

### 8.3 Increments, corrections and eligibility

A fact is due once its `t` is not after the forwarder's clock, the rule the
ledger's own totals use (`RemoteUsageLedger.swift:552`); a fact in the future
waits as a dirty hour until it is due, and the wake-up's next due time (§ 8.1)
brings the publisher back for it. Coverage may say `complete` while such a
fact waits, because `complete` is defined over due facts; keeping it
`catching_up` instead would hold a producer with one skewed timestamp years
ahead in `catching_up`, and its days partial, for years. Every due ledger fact
is either eligible (inside the forwarding bounds, § 4.8) or `out_of_bounds`.

- The forwarder rebuilds the whole part set of a `(via, tool, hour)` from the
  ledger whenever anything in that hour changes, so parts are idempotent by
  `lid` and a repeated rebuild changes nothing.
- An upsert that changes a fact's hour or tool removes it from the old
  `(tool, hour)` and adds it to the new one in the same commit.
- A correction that makes an already forwarded fact ineligible (moved hour,
  changed tool, now out of bounds) removes the old forwarded fact in the
  commit that records the change; an out-of-bounds fact is counted in
  `excluded.out_of_bounds` and its hour becomes a gap.
- The v1 ledger never deletes a fact (§ 1.6). Forwarding deletes a fact only
  in the cases above, on withdrawal (§ 8.8), or when the user clears the
  subject. It never deletes a fact because of a handoff in V1 (§ 9.5).
- Facts of every source generation are forwarded and counted, matching what
  the Mac counts today (§ 1.6).
- The first backfill takes `snapshot_sequence` from the ledger, then forwards
  the facts in hour order in bounded batches, advancing `forwarded_through`
  with each (§ 8.4), then forwards imports after `snapshot_sequence`
  (`catching_up`), then marks `complete` (or `gap`).

### 8.4 Commit plan and recovery

"The backfill is finished" is a coverage state, never the transport
`complete` flag. Every forwarding batch is committed as a complete, visible
head with the coverage record updated in the same commit, so each batch is
visible on every device as soon as it is accepted and the importer's own
usage keeps flowing during a long backfill. `complete: false` is used only
where the publisher already needs it:

| Work in this run | Commit | Must hold |
| --- | --- | --- |
| The importer's own usage increments | `complete: true` when the publisher's own state is complete | as today |
| A backfill batch: whole hours in hour order | `complete: true`; coverage (`backfilling`, `forwarded_through` = the hour after the batch) in the same commit | every hour in the batch is complete within it |
| Corrections and imports after the snapshot | `complete: true`; coverage (`catching_up`, `pending` updated) in the same commit | both hours of a moved fact in the same commit |
| One hour whose parts exceed one commit | `complete: false` for every commit but the last of that hour; the last is `complete: true` with coverage | readers keep the previous state of that hour until it is whole |
| A cross-hour correction that cannot fit one commit | `complete: false` until both hours are written; the last commit `complete: true` with coverage | the old and the new position become visible together |
| The publisher's own unfinished pass (an upgrade, a rules change, `state.complete == false`) | forwarding rides in the same `complete: false` commits; coverage advances only in the commit that completes the pass | forwarding never completes the publisher's pass early |
| A definite `507` | the refused commit is dropped and the run replans from the same head (§ 8.5) | the head never skips a number |
| An unknown outcome (timeout, transport error, `5xx`) | the stored commit is resent byte-identical | as today (V2 § 6) |

The forwarder's journal lives in the sync database:
`usage_legacy_journal(via, tool, hour, part, digest, lids, state)` with
`state` `intended` or `confirmed`. Recovery order after a crash, including a
crash between the Relay's acceptance and the journal update:

1. The kernel resolves its outbox first: a stored commit is resent
   byte-identical and the Relay answers `duplicate` if it already holds it,
   so the acknowledgement and the receipts (`usage_published`, which gain the
   two legacy kinds, `SyncStore.swift:821`) are recorded exactly once; a
   definite `507` drops it (§ 8.5).
2. The forwarder compares every `intended` journal row with the receipt for
   its part id. Equal digests make the row `confirmed`; otherwise the row is
   dropped and its hour becomes dirty again.
3. Coverage is recomputed from the confirmed journal and the ledger and is
   written with the next commit. It never counts an hour as forwarded that is
   not confirmed.
4. Dirty hours are rebuilt whole from the ledger (§ 8.3). Because parts are
   idempotent by `lid` and the projector counts each `lid` once per subject,
   a resent hour never double counts, and because a dirty hour is always
   rebuilt, no fact is skipped for good.

### 8.5 Storage limit

The kernel change (§ 11, stage 1): when `send` receives a definite `507`
(`storagePressure`), the Relay rolled the commit back (§ 1.7), so `send`
deletes that commit from the outbox, if the stored bytes are still the ones it
sent, and rethrows; the writer head has not moved, so the next commit reuses
the same number and `previous`. Every path that replays the outbox goes
through `send` (§ 1.7), so a refused commit no longer blocks the collection.
A timeout, a transport error or any other answer keeps the commit and resends
it byte-identical, as today.

The importer's publisher, on a definite `507` for a commit that carries
forwarding:

1. Replans the same work without forwarding parts and without coverage
   changes, so its own `usage_hour` and day records keep syncing. If an hour
   split across commits (§ 8.4) was left unfinished, the replanned commit
   also deletes that hour's new parts; a deletion never grows stored bytes
   and is always accepted (V2 § 8).
2. Pauses forwarding and tries one small commit that marks the pause in the
   coverage record. The state stays what the pass is: `backfilling` stays
   `backfilling`, `catching_up` stays `catching_up`, and a `complete` record
   becomes `catching_up` with its unforwarded hours below
   `forwarded_through` in `pending` (later hours are partial by the
   `catching_up` rule from `forwarded_through` on);
   `snapshot_sequence`, `forwarded_through`, `imported_through` and the fact
   fields are unchanged, and an open-ended `storage_limit` gap is added from
   the earliest hour not yet forwarded. The pause is never written as
   `gap`, which means the pass finished (§ 8.7); readers see "importing,
   paused" (`history_reason` `storage_limit`, § 4.11), and the unknown days
   stay partial by the `backfilling` or `catching_up` rule. That commit can
   be refused too: then the pause is kept locally only and this Mac reports
   "History sharing paused: shared storage is full". Other devices learn
   nothing new: they keep the last verified statistics, and for this subject
   they can claim completeness only up to the last published coverage
   (`imported_through`, `forwarded_through`). If that coverage says
   `complete`, they keep showing it complete through that watermark; they do
   not learn that newer v1 data exists or that a gap began after it.
3. Resumes only on a user action after space is available (deleting old
   results or other data, or a larger limit). Resuming continues the same
   pass: the state, `snapshot_sequence` and `forwarded_through` are those of
   the paused record, and the `storage_limit` gap is removed in the first
   accepted forwarding commit. Nothing accumulated during the pause is lost:
   the journal rows of the dropped commit never got a receipt, so § 8.4
   step 2 already made their hours dirty; ledger changes during the pause
   raised the ledger revision and dirtied their hours; `imported_through`
   did not advance, because no import after it was forwarded; and `pending`
   is recomputed from the dirty hours with that first commit.

If the importer's own records are refused too, the publisher's existing retry
applies (`retryAt`, `SyncUsagePublisher.swift:133`); forwarding stays paused.
§ 6 step 14 states the projector's own behaviour.

### 8.6 Grok total-only facts and the difference report

A v1 Grok fact with `total_only` set is a context-size snapshot, not usage.
It is forwarded with `ex: "context_size"` so the history stays auditable,
and it is excluded from tokens, cost and request counts. Grok facts are
therefore forwarded like any other, and `fact_count` and `facts_digest`
include them (§ 4.9). Other tools' `total_only` facts count as tokens,
unpriced.

The importer shows a difference report per subject when sharing is enabled
and whenever it changes. Every ledger fact falls in exactly one class, in the
priority of § 6 step 4:

```text
v1 ledger tokens (as counted today)        T_v1
  facts at or after the handoff hour       T_after      (after_handoff)
  facts outside the forwarding bounds      T_bounds     (out_of_bounds)
  Grok context snapshots                   T_context    (context_size)
  tokens in the shared statistics          T_shared     (counted)
T_v1 = T_after + T_bounds + T_context + T_shared
```

Fact counts are reported the same way, and the report says separately how
many facts were forwarded (counted and context-size facts) and how many
contribute (counted only). The importing Mac's own Linux figure can fall by
`T_context` when it adopts the unified result; that is a correction, not a
loss.

### 8.7 Coverage states and unknown days

| State | Meaning |
| --- | --- |
| no record | Sharing not enabled, or enabled but the first commit has not arrived |
| `backfilling` | First pass running (or paused, with an open `storage_limit` gap); every visible batch is whole, days from `forwarded_through` on are unknown |
| `catching_up` | First pass done; imports after `snapshot_sequence` or corrections (`pending`) being forwarded, possibly paused as above |
| `complete` | Every due fact in the ledger through `imported_through` is forwarded or excluded, and `pending` is empty |
| `gap` | The pass finished; complete as far as the ledger goes, with known missing ranges in `gaps`: the ledger starts after sequence 1, facts out of bounds, or the probe reported v1 `stuck`. A storage pause never produces this state (§ 8.5) |
| `withdrawn` | The importer withdrew sharing; facts are deleted |

The projector derives each legacy subject's history state (§ 4.11) from the
selected importer's trusted coverage (§ 6 step 1):

- History unknown, with `history_reason` (§ 4.11), first that applies:
  - `importer_unavailable`: the selected revision's importer is unavailable
    in `usage` (A6), so none of its coverage or facts can be read;
  - `revision_missing`: a readable coverage record names a subject that has
    no readable revision (§ 6 step 2);
  - `coverage_missing`: sharing is on but the importer has no visible
    coverage record for the producer (it cleared its whole `usage`
    collection with `disable()`, `SyncUsagePublisher.swift:101–112`), or its
    coverage does not verify and the projector holds no trusted set for it
    (§ 6 step 1);
  - `not_started`: the first forwarding commit has not arrived, or the
    coverage is `backfilling` with both `first_t` and `forwarded_through`
    `null`.

  The both-`null` test applies only while the state is `backfilling`: a
  finished pass always has a `forwarded_through` (§ 4.9), even for a producer
  whose ledger held no due fact or only `out_of_bounds` facts. Its figures
  are never presented as complete or as zero; no day is marked, because the
  unknown range is not known, and the group total is labelled as missing
  that history (§ 7.3).
- Importing (`backfilling`): every day, in the subject's `time_zone`, from the
  day containing `forwarded_through` through the projector's current day is
  partial.
- Importing (`catching_up`): every day a `pending` range touches, and every
  day from the day containing `forwarded_through` on, is partial.
- Gap: every day a gap range `[from, to)` with both ends known touches is
  partial. An open-ended gap (`to` null) runs through the projector's current
  day. A gap with `from` null (`before_first_sequence`) marks no day; it is
  shown on the subject only, because its start is unknown, through the state
  record's `earlier_missing` (§ 4.11), whatever the subject's `history`.
- Importer revoked: a coverage record whose owner is revoked (with a complete
  `last`) while its state is `backfilling` or `catching_up` is treated as
  `gap` from `forwarded_through` (reason `importer_revoked`, derived from the
  roster and written only in the state record's `history_reason`, never in
  the coverage), because nothing will ever advance it. An importer revoked
  with a `complete: false` `last` is unavailable instead: history unknown
  (`importer_unavailable`). Changing the importer to clear it is P2 work.
- Check failed: § 6 step 1.
- Withdrawn: the selected revision has `sharing: false`, or sharing is paused
  (`sharing_paused`, § 4.6).

V1 promises only that forwarded history equals what the importer's ledger
holds. It does not prove the probe delivered everything to the importer;
that evidence is P2's.

### 8.8 Consent and privacy

Including a v1 machine in one Mac's totals (`remoteCostIncludedMachineIDs`)
is not consent to share its history. Sharing is a separate per-machine switch
on the importer, explained before it is turned on: the machine's usage
history, model names and its name will be readable by every device in the
group. That includes viewers: an iPhone holds `usage:r`, so it downloads,
decrypts and stores the forwarded history in its local store even though it
never indexes or shows the facts (§ 4.2); and it includes revoked devices'
local copies made before revocation.

Turning it off, on any full Mac, writes a withdrawal revision (§ 4.6). From
then on the projector ignores the subject's legacy facts (§ 6 step 2) and
marks the frozen days that include them unavailable (§ 6 step 12); readers
mark the old figures as awaiting republication until it does (§ 7.1 item 6).
The importer persists sharing off (§ 4.6), deletes its forwarded records with
tombstones and sets its coverage to `withdrawn`; another Mac cannot delete
them for it. A bound writer's v2 usage is not withdrawn (§ 6 step 11). Copies
a device already stored cannot be recalled, and old clients keep what they
cached. Restoring is always the user's explicit action on the importer
(§ 4.6) and starts a fresh backfill: coverage moves from `withdrawn` to
`backfilling` with a new `snapshot_sequence` (the ledger's `last_sequence` at
the restore), `forwarded_through` `null` and no facts, and the history is
forwarded again in hour order (§ 8.3, § 8.4). Days that became unavailable
stay so.

### 8.9 Retention

`usage_legacy_hour` does not follow the 400-day `usage_hour` rule
(`SyncUsagePublisher.swift:136–147`, `SyncUsageIndex.swift:194, 248–257`).
In V1 a forwarded fact stays while sharing is on, whatever its age; the index
must not expire `usage_legacy_facts` by age. Facts are removed only by
§ 8.3's cases. A fact older than 400 days at the first backfill is forwarded
like any other; on a day that is already final it is new history, reported
and not added (§ 6 step 12). Writer events and cross-device duplicate
evidence do expire at 400 days in the index (§ 1.7); § 6 step 12 says how
days are frozen before that.

## 9. Handoff contract

### 9.1 Fields

§ 4.7. The writer's own marker stays as the protocol defines it, in its
`device` record: `replaces: {"via", "hour"}` (`SyncUsage.swift:203–208`).

### 9.2 Classification and decisions

A marker (writer `w`, `via` `v`, hour `h`) is valid when its device is a
`source` that writes `usage` (a writer, V2 § 4.1), active or revoked (a
revoked writer is read at its roster `last`, A6), `via` is a UUID, `hour` is
a valid UTC hour, and the projector (or Mac reader) has verified the writer's
`device` head (§ 6 step 3).

Effective decisions. For one `via`, take its valid handoff records with
`sequence` 1, resolutions included. A record is superseded when a valid
resolution names it in `resolves`; the records not superseded are the tips.
For each writer, its tips give its effective decision when they agree on
`binding` and `hour`. The `via` is in conflict when one writer's tips
disagree, or when tips of more than one writer are `bind`. A resolution
decides the whole `via`, not one `(via, writer)` pair: the writer of the
record it keeps takes that decision, and every other writer whose records it
names, all now superseded, has an effective `reject`.

Classification runs in two steps, the same on the projector, in the Mac
index, for custom selections and in the reference reconciler, from the same
records and, for a conflicted `via`, the same applied set (§ 9.3), so the
result does not depend on arrival order:

1. **Contracts in force.** Every effective `bind` of a `via` that is not in
   conflict is a contract: H = its `hour`; legacy facts of `v` count for
   `t < H`, the writer for `t ≥ start`. It applies whether its writer is
   active or revoked. A bound writer's later `device` record without
   `replaces`, or with a marker naming another hour, changes nothing: the
   contract stands and Macs show the difference as a diagnostic.
2. **Other markers.** Then every valid marker not bound in step 1 is
   classified:

| Case | `link` state | What counts |
| --- | --- | --- |
| No legacy subject of `v` with `sharing: true` in the group scope | `own` | `w` is its own writer subject from `h` (`t ≥ h`); `v`'s legacy facts are in no shared result. A writer that names a v1 producer nobody shares is never held forever |
| Effective `reject` for `(v, w)` | `rejected` | `w` is its own writer subject from the reject record's hour; the marker does not bound `v`. This holds whether or not `w` still has a marker and whether or not `v`'s legacy subject is still shared (a withdrawal does not undo a reject). With no marker and rejects on several vias, the lost decision's own via decides if one of them is that via, else the smallest via in UTF-8 order |
| A legacy subject of `v` with sharing on, no effective decision for `(v, w)`, no contract for `v` | `waiting` | `w` is held; legacy facts of `v` count without an upper bound; days from `h` on are partial for the subject |
| A contract for `v` with another writer that is active | `conflict` | `w` is held while its marker names `v`; the bound writer keeps counting. Reject writes a `reject` for `(v, w)` (`w` becomes `rejected`); Confirm writes a `bind`, which puts `v` in conflict (§ 9.3) |
| A contract for `v` whose writer is revoked, and `w` is a different writer | `needs_recovery` | `w` is held (§ 9.4) |
| `v` in conflict | `conflict` | § 9.3 |

Confirm and Reject are offered only for an active writer; a revoked writer
with an undecided marker stays held.

A rejected writer always counts as its own device from its reject record's
hour, whether or not it still has a marker and whether or not the `via` is
in conflict; its events before that hour are not counted. A rejected writer
is one with an effective `reject` for `(v, w)`, or one whose `reject` § 9.3
keeps applied. A writer with no marker and such a record is therefore not
`none` with no lower bound: it is `rejected`, bounded below at that hour.

Decisions. In V1 every binding is confirmed by the user, because no writer
has pairing-time approval until P2: the projector writes a `bind` or `reject`
record with `decision` 1 only when the user confirms or rejects the link on
that Mac, after it showed the writer, the machine and the hour. When sharing
is enabled for a producer that a counted writer already names (the writer
was `own`), the writer becomes `waiting` and the app asks at once, on the
statistics Mac. Once bound, the writer moves under the legacy subject with
the same H, its marker hour, so nothing is counted twice and nothing before H
is taken from the legacy history.

Lost decisions are not recovered automatically. A decision for writer `w`
in subject S is lost when the reference result's state record for S says
`link: "confirm_again"`, or names in its `handoffs` (§ 4.11) a record that
is no longer readable. The lost state applies by these rules, in order:

1. A readable, valid decision for `w` on S's `via` always wins over the lost
   state. For example, the `bind` that was applied is unreadable but a valid
   `reject` of `w` at hour h is present and the `via` is not in conflict:
   `w` is `rejected`, counted from h, with or without a marker.
2. Otherwise, the lost state holds `w` only while `w`'s current marker still
   names S's `via`, or `w` has no marker. If the marker now names another
   `via`, the marker decides: `w` is classified as for any marker on that
   `via`.
3. A held writer is `confirm_again`: its subject's days from `h` are
   partial, and the statistics Mac asks the user to confirm again, which
   writes a new `decision` 1 record with the same hour. A lost writer with
   no marker and no readable record starts its partial range at its first
   event, because H is in no record it still has (§ 13.2).
4. When one writer is lost in two subjects, the subject whose `via` is
   smallest in UTF-8 byte order is used.

Waiting retracts. While the writer is `waiting`, its usage, which the group
total already counted under its writer subject, leaves the group total and
the writer's device view, and every day from `h` through the current day is
`partial` for the legacy subject and the group; the app says so when the user
enables sharing ("<writer>'s usage from <h> is held until you confirm the
link"). Frozen days keep their snapshot (§ 6 step 12).

Bucketing after binding. Every event of the writer from H on is bucketed in
the legacy subject's `time_zone`, not only events after the binding, because
the binding time is in no record. Non-final days are recomputed under the
legacy labels, so labels move where the zones differ. Final days are not
recomputed (§ 6 step 12): the writer's own device records for them stay under
its UUID, outside the group scope, and its device card merges them (§ 7.1).
After a withdrawal the writer keeps the legacy zone (§ 4.11).

The contract is the binding. No subject revision is written for it; the
legacy subject's `writer` field stays `null` (§ 4.6). A fixed H changes only
by a valid resolution of a real conflict, to the hour of one of its
candidates (§ 4.7).

### 9.3 Conflicts

A conflict never settles H at the minimum or the maximum. It freezes what
was applied and asks (A12 (c)); the provisional bound of row (c) below holds
writers back and decides nothing. Handoff records are evidence that stays: a
record written on a claim branch that later loses is still valid (§ 4.7), so
decisions advanced on different branches meet as a conflict and stay frozen
until the statistics Mac resolves it; a late branch never silently replaces a
fixed H.

The applied set is the set of handoff records a reference result applied,
read from its state records (§ 4.11). For the projector the reference is its
own last published result, or after a takeover the result it inherited
(§ 6 step 12); for a Mac reader, its index and its custom selections, the
result it accepted; nothing before adoption. While `v` is in conflict,
applied decisions stay applied. The surviving applied set is the applied
set's still-valid records of `v` that are among the conflicting tips:

| Surviving applied set | `v`'s legacy facts | Writers |
| --- | --- | --- |
| (a) Coherent and contains a `bind` | Bounded at that confirmed H (`t < H`) | The bound writer counted from `start`; an applied `reject`, or an effective `reject` outside the applied set (§ 9.2), keeps its writer counted as its own subject from that record's hour; every other writer in the conflict held |
| (b) Coherent and contains only `reject`s | No upper bound | The rejected writers, and any writer with an effective `reject` outside the applied set (§ 9.2), counted as their own subjects from their reject records' hours; every other writer in the conflict held |
| (c) Empty, or its records disagree | Bounded at the earliest disputed `bind` hour when any `bind` tip exists; no bound when the conflict is between `reject`s only | A writer with an effective `reject` counted as its own subject from that record's hour (§ 9.2); every other writer in the conflict held |

A conflict between `reject`s only arises when one writer's `reject` tips
disagree on `hour`: no tip moves `v`'s history, so in (c) it stays unbounded,
and the writer, which has no effective decision, is held until a
resolution. An effective `reject` that a row counts without its being in the
applied set does not join the applied set by being counted: effective
decisions and previously applied decisions are kept apart. In all three rows, every day from
the earliest conflict hour through the current day is partial for the
subject and the group, and the subject shows "Move conflict" with the
writers and hours involved. Two paths with the same records and the same
applied set give the same result whatever the arrival order (§ 12.2).
Nothing is deleted (§ 9.5), so the resolution loses no data.

Resolving. The user resolves on the statistics Mac by choosing one of the
conflicting decisions. The projector writes a resolution (§ 4.7) that names
every current tip taking part in the conflict, across all writers of the
`via`, the chosen one included; copies the chosen record's writer, binding,
hours and marker fields; and has `decision` one more than the highest it
names. A conflicting record that arrives later and is not named makes the
`via` conflict again. Two resolutions written in two places that disagree are
themselves conflicting tips, frozen until one resolution names both. A fixed
H therefore never moves silently, and never twice from the same records.

### 9.4 Successor writers

The probe keeps H through rejoin; after revocation a replacement identity
starts at H if the old identity never sent usage, and otherwise at a replay
hour no earlier than H (probe `docs/PROTOCOL-V2.md` lines 69–79). V1 does not
derive a start for such a writer: any fixed rule from the previous writer's
last delivered hour can exclude events of the old identity's final hour that
it never delivered, with or without portable ids. A valid marker from a new
writer for a `via` whose bound writer is revoked is therefore classified
`needs_recovery` (§ 9.2): its events are held, days from its marker hour are
partial, and the Mac explains that this machine needs a recovery step that a
later version provides. V1 stores and reads the successor fields of § 4.7
(`sequence` ≥ 2, `previous_writer`, `start`) so that a later projector's
records validate, but never writes or applies them. P2 replaces this with the
probe's replay floor plus a check that the replayed range is covered.

### 9.5 Bounds at every layer

| Layer | Rule |
| --- | --- |
| Probe, v1 upload | Keeps uploading during grace, including late facts before H (P2 behaviour of the probe, already implemented) |
| Importer, v1 import | Imports everything idempotently, unchanged |
| Importer, forwarding | Forwards every eligible fact regardless of H. It never deletes forwarded facts because of a contract in V1, so a wrong or contested H loses nothing; the difference report counts facts at or after H as `after_handoff` (§ 8.6). Deleting them is P2 clean-up after end-to-end evidence |
| Mac index | Applies § 9.2 from the records it holds: `via` records and legacy facts only `t < H` of an effective contract, a bound writer only `t ≥ start`, an `own` writer from its marker hour, a `rejected` writer from its reject record's hour, `waiting`, `confirm_again` and `needs_recovery` writers held, a conflicted `via` by § 9.3's rule with this Mac's applied set, and v1 unbounded where no contract applies. The result does not depend on arrival order. This replaces the `min()` at `SyncUsageIndex.swift:211` and adds the writer lower bound beside `eligible` (`:185–187`). Built in the background before adoption; request lists use it from adoption on (§ 7.1) |
| Mac old local path | From adoption, `costContribution` returns replacements from effective contracts on both branches, read from the index independently of cost authority, so `RemoteUsageLedger.costSnapshots` cuts the v1 copy at H (`:551–552`) in the same step that starts counting the writer (§ 7.1). Before adoption it is unchanged |
| Projector | Re-checks every bound in § 6 step 3 regardless of what publishers did |
| Viewer | Applies nothing itself; it accepts only results whose manifest passes A8, and the state records name the contracts applied |

### 9.6 Meeting P2

The probe has two paths (probe `docs/PROTOCOL-V2.md` lines 26–67):

- **v1 available.** Join schedules H at the second upcoming UTC hour,
  publishes the marker before any v2 usage, keeps v1 uploading through a
  grace period (six hours by default), publishes v2 usage only from H, and
  holds H fixed once the marker is accepted (lines 28–46, 69–79). In V1 the
  marker makes the writer `waiting` (or `own`) until the user confirms; a
  confirmation before H changes nothing until H; late v1 facts before H keep
  being forwarded during grace; facts at or after H stay forwarded for audit
  and the projector's bound keeps them out; the writer counts from H.
- **v1 unavailable.** The operator runs `migrate --from-hour` and may select
  the current hour or an earlier one (lines 48–67), with no grace period. The
  marker names a past H, and v1 facts with `t ≥ H` may already be forwarded;
  they stay, the projector's bound (§ 6 step 3) excludes them once the
  contract exists, and the difference report counts them as `after_handoff`.

In both paths the marker lies within the writer's `device` feed; at a reader
it can arrive after the writer's `usage`, which § 6 step 3 handles. P2 adds
pairing-time approval, a `sealed` coverage state proven against the probe's
final v1 sequence, deletion of forwarded facts at or after H, grace
reconciliation and v1 revocation. Protocol § 14 must be revised accordingly:
it still says the probe stops v1 once its first v2 commit is accepted
(V2.md lines 555–556), which the probe no longer does.

## 10. Compatibility

### 10.1 What old clients do with the new data

The protocol carries unknown collections and ignores unknown kinds (V2.md
lines 65–70). The code does the same:

- Roster: collection names are validated generically, `[a-z][a-z0-9-]`, at
  most 32 bytes (`SyncCrypto.swift:218–224`); `usage-summary` passes. 1.12.0
  parses rosters with the same rule (`Sources/VibeBarCore/DeviceSync/
  SyncRoster.swift:122–128` at tag `v1.12.0`).
- Unknown collection: `SyncRecord.open` returns `nil` for a collection not in
  `known` (`SyncRecords.swift:81, 95`; at `v1.12.0`,
  `Sources/VibeBarCore/DeviceSync/SyncRecords.swift:81, 95`). The store still
  verifies the head and digest and keeps the record with a `NULL` payload
  (`SyncStore.swift:517–528`); readers select `payload IS NOT NULL`
  (`SyncStore.swift:620`).
- Unknown kind in `usage`: `SyncUsage.validatePayload` returns `nil`
  (`SyncUsage.swift:135`; at `v1.12.0`, `DeviceSync/SyncUsage.swift:134`), so
  the record is stored without payload, and the index skips it
  (`SyncUsageIndex.swift:429–433`). A 1.12.x Mac does not count
  `usage_legacy_hour`.
- Current iPhone build: the app pins the kernel at `a9feea36`
  (`vibe-bar-ios/Packages/VibeBarMobile/Package.swift:15–16`), which has the
  same `known` list and the same `usage` kind rule. Its `usageDays()` reads
  every visible `usage` payload of other devices and skips `NULL` ones.
- Viewer grant: an old full approving a phone grants only its own viewer
  table (`DeviceSyncEnrollment.swift:265–266`), without `usage-summary`. A
  new full repairs the grant through `viewerGaps`
  (`DeviceSyncEngine+Collections.swift:20–56, 79–88`) once
  `SyncJoinRole.viewerGrants` lists `usage-summary`.
- Writers: the probe validates roster collection names generically
  (probe `src/vibebar_probe/v2/roster.py:61–76`) and seals only to `device`
  and `usage`.
- Upgrade: a 1.12 store holds `usage-summary`, `usage_legacy_hour` and
  `usage_legacy_coverage` records without payload, in the visible phase and,
  when it was mid-way through a multi-commit publication, in the staged phase
  too; staged rows without payload are copied into the visible phase
  unchanged when the head completes (§ 1.7). The new build must extend
  `rereadUnreadable` to `usage-summary`, and run it for `usage` and
  `usage-summary` over both the visible and the staged phase, then raise
  `payloadReaderFormat` (`SyncStore.swift:299`). Otherwise a device upgraded
  from 1.12 keeps the first batches of a publication without payload for
  good, and A8's counts and digest never match there.
- Old full devices keep publishing `usage_cost_day`, `usage_token_day` and
  `usage_hour` unchanged; the projector needs them as inputs.

### 10.2 Expected differences

During a mixed-version period an old client keeps today's figures and a new
one shows the unified result. They differ by cross-device deduction on
viewers (§ 1.2), writers (§ 1.1) and forwarded v1 history (§ 1.4–1.5). No
derived result is written back into an old kind for old clients. Release
notes say so.

Three figures must not be confused. The standalone figure on the importing
Mac (`preSyncAggregations`) includes v1 usage: unbounded before adoption, as
today, and cut at H once the Mac has adopted and a contract exists (§ 9.5).
The old authoritative group total, which an importing Mac shows once it has
adopted a published total, never contained v1 usage (§ 1.5). The new group
total contains the Linux history and the writer from the first accepted
manifest on. A new Mac before adoption shows exactly the old figures (§ 7.1).
Old clients keep counting the v1 copy unbounded in the standalone figure and
never count the writer.

### 10.3 Must be tested with shipped versions

With Mac `v1.12.0` and the newest 1.12.1 Dev build, the iPhone build at
`a9feea36`, a v1 probe and a writer from the probe's `feat/v2-writer` branch:

1. Each accepts the roster version that adds `usage-summary`, and every
   existing collection keeps syncing.
2. A `usage` head carrying `usage_legacy_hour` and `usage_legacy_coverage`
   verifies on old devices, which keep showing the importer's other usage.
3. An old full pairs a new viewer; a new full repairs its grant; the viewer
   reads the summary.
4. An old full revokes the projector: the roster rotates `usage-summary`
   with packets for remaining readers; new clients show a vacant authority.
5. An old full pairs a new full; the new full gets `rw` on `usage-summary`.
6. A device upgraded from 1.12 decodes the `usage-summary` and legacy records
   it stored without payload, including ones stored staged during a
   multi-commit publication.

## 11. Delivery plan

Five stages, each merged behind an internal feature gate that stays off until
stage 5's release gate passes. Protocol, Mac, iPhone and probe are separate
repositories, so a stage can be several linked pull requests; kernel and Mac
changes land as separate pull requests here. Two levels of switch: the
release feature gate decides whether the feature may run, register
`usage-summary` and publish at all; per-device adoption at the first accepted
manifest (§ 7.1) decides when a device switches. With the gate off no new
collection, roster version or network write appears and nothing a user sees
changes.

Order. Stage 2 merges before stage 1: the calculator is offline and needs no
kernel change, so it carries temporary decoders, subject revision selection
and handoff validation of its own until stage 1 lands, and then hands them to
the kernel (`VibeBarSyncKit`) as the table below says. Stages 3–5 follow
stage 1.

| Layer | Owns |
| --- | --- |
| `VibeBarSyncKit` shared rules (from stage 1) | Wire validation, decoding of verified payloads, subject revision-chain selection (§ 4.6), handoff legality and conflict resolution (§ 9.2–9.3). They hand the calculator resolved inputs, the same on Mac and iPhone |
| Core calculator (`UsageProjection`) | Time filtering and handoff bounds on resolved decisions, per-axis winners, pricing, aggregation, final days and freezing (§ 6 steps 3–13) |
| Reference reconciler (§ 12.1) | Its own independent business decisions (handoff outcomes, winners, bounds, pricing totals, markings), reached by its own route; it never calls the calculator |

There is exactly one production entry point, `UsageProjection.run`; the
projector, custom selections and the debug entry all go through it. The
reconciler is internal to VibeBarCore and reachable only from tests; the
debug comparison of § 12.1 arrives in stage 5 as a Core-side function that
returns the differences, so the app never calls the reconciler itself. The
calculator's input checks: a device id that appears twice in the input is a
failure of the run; two trusted legacy sets for the same importer and subject
resolve to the one with the higher head. Every new
digest input is an object at the top level (a list goes inside a named
field, never hashed as a bare array). `SyncCrypto.hash` today turns any
non-object value into the hash of an empty object, so all bare arrays
collide; stage 1 adds a checked digest entry for the records of this page
that rejects a non-object top-level value.

### Stage 1: protocol and kernel compatibility

Goal: every new record can be stored, parsed, validated and read safely.

- `vibebar-protocol`: viewer role gains `usage-summary` `r` (§ 4.1); a
  definite `507` means nothing was stored and the head number may be reused
  (§ 6, § 8); § 12 gains the collection, its seven kinds (every commit
  complete), the two legacy kinds, the digests of § 4.1, record-level
  isolation and unchanged payloads, and the rules of § 5; § 14 replaces
  "republishes as `usage_hour` with `via`" with forwarding, the handoff
  contract of § 9 and the probe's future-hour H with grace (it still says the
  probe stops v1 at its first v2 commit, V2.md lines 555–556). Schemas, and
  Swift and Python vectors for every digest (a non-ASCII `event_key` for
  `lid` included), chain selection (siblings, orphans, revoked publisher and
  sibling, epoch jump), unavailable owners, acceptance (exemptions, the
  checkpoint floor, a malformed day), `pricing_digest`, a manifest and a
  checkpoint at their bounds, revision selection, handoff decisions with
  valid and invalid resolutions, and `restart` with and without a
  checkpoint.
- Kernel: `SyncCollection.usageSummary` in `SyncRecord.known`,
  `validatePayload` (32 KiB in `payloadLimit`) and `SyncJoinRole.viewerGrants`
  as `.read`; `rereadUnreadable` extended to `usage-summary` and to the staged
  phase, with a `payloadReaderFormat` bump (§ 10.1); `send` drops a commit on
  a definite `storagePressure` when its bytes are unchanged and rethrows
  (§ 8.5), limited to the new publishing paths while the gate is off;
  `usage_legacy_hour` and `usage_legacy_coverage` in `validatePayload`, the
  `makeCommit` identifier check (`DeviceSyncEngine.swift:946`) and the
  receipt list (`SyncStore.swift:821`); validators of every new kind return
  `nil` on a field error and a valid payload unchanged; `SyncUsageSummary`
  (validators, digests, A1–A2, A6–A8, revision selection, handoff decisions)
  shared by Mac and iPhone; `SyncViewer.usageSummary()` with paged
  kind-filtered reads, `consistent` rescans and a store table for the last
  accepted result and the adoption mark; the iOS build (`AGENTS.md`).
- Registers no collection, publishes nothing, changes no existing path.

Acceptance: every existing sync test passes; Swift digests equal the protocol
vectors; old and new clients keep their heads usable with the unknown
collection and kinds; rows a 1.12 store kept without payload, visible or
staged, decode after upgrade; a head with one malformed `usage_legacy_hour`
beside valid `usage_hour` and `usage_cost_day` records stays `current` with
the others visible; a definite `507` is followed by a smaller commit at the
same head number, and a timeout is resent byte-identical; the macOS and iOS
kernel targets build; with the gate off there is no new collection, roster
update or network write.

### Stage 2: projection calculator and reference reconciler

Goal: show that given inputs produce one correct result before anything is
published; the stage that deserves the most review.

Scope: the offline `UsageProjection` in `DeviceSync/`, § 6 steps 2–13 (writer
and legacy normalisation, scope and the two-step handoff classification,
per-axis winners with scope-parameterised views beside today's, account
rules with the Grok remainder, pricing moved out of `RemoteUsageLedger` into
a shared function returning `nil` when unpriced, group, device and state
records, final days with their markings, inheritance and
`unrecoverable_through`), with the temporary decoders, revision selection and
handoff validation that move to `VibeBarSyncKit` when stage 1 lands (see
Order above), and the reference reconciler (§ 12.1). No Relay, no user
interface.

Acceptance: every § 12.2 fixture that needs no Relay passes; the
three-device coverage case counts once; winners follow a changed selection;
Linux usage and the Grok remainder do not overlap; a frozen day with a
negative deduction (two fulls at 100, a deduction of 100, a writer at 20:
120) is inherited at 120 by a takeover whose full baseline has moved to 230;
shuffled order, splitting and paging leave the output unchanged; model ties
are deterministic; two Macs in different zones produce byte-identical
records; the reconciler agrees independently, on records and fingerprints,
and a mutated day or fingerprint makes the comparison fail;
`UsageProjection.run` is the only production entry point.

### Stage 3: v1 history forwarding and the Mac's raw index

Goal: the projector obtains the full Linux history without reading the v1
ledger.

Scope: the ledger revision counter; the forwarder inside
`SyncUsagePublisher.publish` (§ 8: wake-up, journal and recovery, parts,
coverage, commit plan, `507` replanning, Grok exclusion, difference report,
withdrawal and restore, the persisted sharing state of § 4.6); `disable()`
clears the whole `usage` collection, forwarded history included
(`SyncUsagePublisher.swift:101–112`), so the switch says so and the subject
then reads history unknown; index tables for legacy facts, coverage, handoff
records and subjects with a `usageIndexFormat` bump; `usage_legacy_trusted`;
`usage-summary` in `DeviceSyncEngine.currentCollections` behind the gate.
Reachable only from a debug entry or tests.

Acceptance: Linux data publishes with no local usage change; the importer's
own usage keeps updating during the first backfill; forwarded eligible facts
equal the ledger at a frozen read watermark; repeats, re-splitting,
cross-hour upserts, tool changes and out-of-bounds corrections converge; a
malformed part never lets a `complete` history be accepted; a crash between
the Relay's acceptance and the journal update recovers without double count
or skip; a forwarding `507` does not block the importer's own usage; nothing
is forwarded with sharing off; existing statistics are unchanged with the
gate off.

### Stage 4: authority, adoption, takeover and recovery

Goal: publish the result reliably to the whole group.

Scope: claims, checkpoints, subject revisions, handoff confirm, reject and
resolve, publication in complete batches with persisted progress, the stored
last accepted result, the takeover floor and price confirmation, final-day
inheritance, the `507` stop, A12, cold start and recovery mode, a hidden
end-to-end debug entry; everything runs on a loopback Relay without changing
a user's figures.

Acceptance, in at least these scenarios: A becomes the first projector;
A → B; A → B → A; concurrent takeovers; a takeover before inputs caught up; a
price change at takeover; a `507` mid-publication; the statistics Mac
revoked; a new iPhone with no cache; a Linux link conflict; a withdrawal.
In each, no half-published result is accepted, a higher epoch never makes
older inputs acceptable, a change of branch never changes an effective H, an
unrecoverable case stops and asks (A12), a device rebuilding from synced
records reaches the same result or the same unrecoverable diagnosis, and with
the gate off user-visible surfaces, MCP and today's H handling are unchanged.

### Stage 5: Mac and iPhone surfaces, and the release gate

Scope: Mac readers and UI (§ 7: adoption in `CostUsageService`, device
overview, Usage and MCP authority days, custom selections, device cards; the
unified-statistics switch, the statistics Mac and Take Over, history sharing
with the consent text of § 8.8, Confirm, Reject and Resolve, the difference
report, states and hints; strings from `vibe-bar-i18n`) and
`docs/device-sync-collections.md`; iPhone (kernel pin to stage 1,
`MobileSyncModel` on `usageSummary()` with `usageDays()` only before
adoption, `UsageReport` with independent device figures, screen catalogs,
privacy-sensitive subject names in widgets); probe (no V1 behaviour change; a
test that a writer accepts a roster listing `usage-summary` and still seals
only to its granted collections).

Storage measurement on real data, not per-fact estimates. The Relay needs no
change, but the hosted limits (V2 § 8) must leave room for both views and for
forwarded history, which never expires in V1 (§ 8.9). Measure encrypted bytes
per 1,000 forwarded facts, daily growth, the backfill peak and the overhead of
corrections and tombstones from a real v1 ledger; the projector's collection
for a real group, group and device views separately, while a deposed result
and a new one coexist; what an iPhone downloads, decodes and stores, its
cold-sync time and memory, and the Relay's monthly transfer for all viewers;
and the canonical size of the group's manifest and checkpoint. If full-device
views are too large, dropping them (a `projection_version` change) is the
fallback.

Release gate:

| Check | Requirement |
| --- | --- |
| Mixed clients | A 1.12.x Mac, the iPhone at `a9feea36`, a new Mac and a new iPhone all keep working (§ 10.3, § 12.4) |
| Real host | At least one Linux host still uploading over v1 |
| History | Forwarded history reconciles with the importer's ledger by hour, tool and token component |
| Across devices | For one manifest, amounts and tokens are equal per day on every new device |
| Device views | Unaffected by other devices' deductions |
| Takeover | Moving the statistics Mac leaves history unchanged |
| Cold start | A new iPhone with no local result recovers correctly |
| Capacity | The measurements above fit the limits |
| Privacy | Sharing off, withdrawal and leaving the group behave as § 8.8 says |
| Before activation | With the gate off every existing user-visible behaviour is unchanged |

Turning the gate on can be its own release commit once these pass. P2 probe
work follows once V1 is stable: § 9.6's checks on both probe paths, the
final v1 sequence as evidence, and a published replay floor (§ 9.4). The
writer's retention cutoff already applies the later of the handoff floor and
the rolling 400-day bound (`src/vibebar_probe/v2/client.py:833–834` at
`e7e8473`; probe `docs/PROTOCOL-V2.md` lines 189–191).

## 12. Verification

### 12.1 Reference reconciler

A deliberately naive implementation, in the Mac test target and behind a debug
menu entry. It loads every input into memory and decides each event and fact
on its own: per-axis winners by V2 § 12's ranking, coverage tests, the
coverage check, handoff classification, exclusion classes, pricing, bucketing,
account rules including the Grok remainder, final-day freezing and markings,
and states. Its inputs are the raw full `usage_cost_day`, `usage_token_day`
and `usage_hour` records, writer `usage_hour`, `usage_legacy_hour`,
`usage_legacy_coverage`, subject and handoff records, the group scope, the
reference result's state records (the applied set, § 9.3), the frozen day
records, `unrecoverable_through`, fingerprints and scope snapshots the
projector holds or inherited (§ 6 step 12), the trusted legacy sets
(`usage_legacy_trusted`, § 6 step 1), `now` and the pricing revision. The
per-model price functions read the active table, so the reconciler checks
the revision at entry and after its last priced amount, as the calculator
does (§ 6 step 8); a fixed price table input waits on § 13.2. It may
reuse wire DTOs, day formatting and the per-model price functions (themselves
checked against hand-computed amounts); it must not reuse the index's winner
columns, the `usage_*_adjusted` views, `SyncCostAuthority.table` or the
projector's aggregation, and it reaches handoff decisions by a route that is
not a restatement of the calculator's: a different data shape and a different
order of evaluation. It is internal to `VibeBarCore` (tests reach it with
`@testable import`), so the calculator stays the only production entry point
(§ 11). It returns its expected group, device and state records with their
fingerprints (and, for a custom scope, the days that cannot be computed), and
compares them with the published ones per day, tool and model, in integer
micros and tokens; a mutation test shows the comparison fails on an altered
day and on an altered fingerprint. The debug entry asks for a closed day
window on large groups and reports how many records it loaded.

### 12.2 Fixtures

Each fixture is a fixed set of synthetic records with a hand-written expected
result. Each runs with arrival order, commit splitting and page boundaries
shuffled; for the same final roster, inputs, claim chain, decisions, reference
state records, frozen records, fingerprints, trusted legacy sets, `now` and
rules, the published result must be identical, and so must the calculator's
other outputs: trusted sets, fingerprints and scope snapshots, writer
revision drafts and diagnostics.

| Fixture | Expectation |
| --- | --- |
| Two full Macs share one portable id | Deducted once from the loser |
| Full and writer share one id, full has cost coverage and a day row | Writer copy not counted in cost |
| Same, full lacks cost coverage | Writer copy counted |
| Same, full has cost but not token coverage | `micros` and `tokens` not counted; `ledger_tokens` null for that tool and day |
| Same, full has token but not cost coverage | `micros` and `tokens` counted; not counted in `ledger_tokens` |
| Three devices share one id: the top-ranked full lacks coverage, a second full has a cost row, a writer has the event | Cost winner is the second full; the writer copy is not added; counted once |
| Two fulls and a writer: cost coverage on one full, token coverage on the other | Each axis picks its own winner; each axis counts the request once |
| A custom selection excludes the global winner | Winners decided among the selected devices; the selected copies count once |
| One device holds a failed and a successful copy of an id | The failed copy is a candidate on no axis |
| The same request on two devices with different day labels | Counted once; the deduction lands on the loser's own label |
| Two models tie on micros and tokens | Ordered by name; identical bytes on every projector |
| A revoked full Mac that never had token coverage, with cost rows only on old days | Group `ledger_tokens` null only on those days and tools; set on every other day |
| A full device without cost coverage and with day rows | `ledger_tokens` not nulled by it |
| Full device that lost a portable id to another full device | Its device view shows the request (unadjusted); the group counts it once |
| Two Macs on one Cursor account | Group counts the account once; each device view shows it in full |
| A `gx-*` dashboard row and writer and legacy Grok facts under the same account | Their tokens are added to `covered` per UTC day; the remainder is reduced; tokens counted once |
| Legacy fact replayed and re-forwarded | No change |
| Legacy upsert changing amount, one changing hour, one changing tool | Old contribution replaced; fact moves hour or part |
| A correction that makes a forwarded fact out of bounds | The old fact removed; `out_of_bounds` and a gap hour recorded |
| A forwarded fact with a wrong `ex` | The part ignored; the coverage check fails; history `check_failed`; last trusted set kept |
| A coverage record whose count or digest does not match the decoded facts | Same as above; no `complete` state; the importer's own usage still counted |
| A legacy fact with `t` after `now` | Not forwarded and not counted until due |
| Concurrent revision 1 from two Macs | The lower owner UUID wins when first applied and is named in the state record; a later lower one does not replace it; the loser's facts never count |
| Ten subjects each with two concurrent revision-1 chains, then a takeover | The taking-over Mac reads the applied chains from the inherited state records; nothing is enumerated |
| A withdrawal and a rename on the same parent | The withdrawal is selected |
| A restore by a Mac other than the importer | Invalid |
| The importer holds an observed withdrawal that is no longer readable | Sharing paused: nothing forwarded, no legacy fact counted, history `withdrawn` with `sharing_paused` |
| Events at H − 1 s, H, H + 1 s from v1 and writer | v1 only before H, writer only from H |
| H on a day boundary, a month boundary and a DST change in the subject's zone | Day labels from the fixed zone |
| Grok total-only facts | Excluded; the difference report's `context_size` class equals their sum |
| A Grok total-only fact at or after H | Counted once, in `after_handoff` |
| Non-Grok total-only facts | Counted as unpriced tokens |
| Unknown model | Tokens counted, `unpriced_tokens` set, micros 0 |
| Projector Macs in two time zones | Identical legacy day labels |
| Takeover with identical inputs | Byte-identical day and state records |
| More than 20 models in a day | Top 20 kept, `models_truncated` |
| Writer with events before H (backfill after rejoin) | Excluded below H |
| Writer with `replaces` whose producer has no legacy subject | Counted as its own subject from the marker hour |
| Sharing enabled later for that producer | Writer `waiting` until confirmed; then bound with the same H; no hour counted twice |
| Marker for a shared producer, no decision | Writer held; v1 unbounded; days from the marker hour partial; state `waiting` |
| Reject decision | Writer counted as its own subject from the reject record's hour |
| Conflicting markers | Held, no contract, conflict reported; Mac index result identical whichever marker arrives first |
| Two partitions bind the same producer at different hours | After convergence the `via` is in conflict; the projector keeps its applied decision; days from the earlier hour partial; a resolution naming both settles it |
| A resolution that names the record it sets aside but not the one it keeps | Invalid; the `via` stays in conflict |
| A resolution whose hour no conflicting record had | Invalid; H unchanged |
| A resolution naming a record together with the resolution that already superseded it | Invalid |
| Two disagreeing resolutions of the same conflict written in two partitions | Both tips; the `via` in conflict again until one resolution names both |
| Two writers bind one `via`; the resolution keeps the first | First writer bound; the second `rejected`, counted as its own subject from the hour of its superseded record, the hour of its effective `reject` (§ 9.2) |
| Writer w1 bound to `v`, then w2's marker names `v` | w2 `conflict` and held, w1 counting, no Resolve; Reject makes w2 `rejected`, its own subject from the reject record's hour; Confirm puts `v` in conflict, w1's decision stays applied, Resolve offered |
| A bound writer is revoked, then a new Mac rebuilds its index from the sync database | The contract is restored in step 1; legacy facts count only `t < H`; no v1 fact at or after H returns |
| A bound writer's later `device` record without `replaces`, or naming another hour | H unchanged; diagnostic |
| Writer's `usage` head verified before its `device` head carrying `replaces` | Writer events held, no writer-subject record written; once the marker arrives and is confirmed, v1 is bounded at H, with no double count in any published result |
| Past-H marker (manual path) arriving after the v1 facts for those hours were forwarded | Forwarded facts with `t ≥ H` stay forwarded and are excluded by the projector at once; `after_handoff` in the report equals them; writer counted from H |
| New writer for a producer whose bound writer is revoked | `needs_recovery`; events held; no record written |
| A handoff record the accepted result applied is no longer readable | Writer held, `confirm_again`; confirming writes a `decision` 1 record with the same H |
| Lost decision for w in S, w's marker now names another `via` | The lost state does not hold w; w classified as for any marker on that `via` (§ 9.2 lost rule 2) |
| Lost decision for w in S, w's marker still names S's `via`, and separately w with no marker | w held, `confirm_again`, in both; with no marker and no readable record its partial range starts at its first countable event (a token-cost tool, no `via`) |
| Applied `bind` for w on `v` unreadable, a valid `reject` of w at hour h present, no conflict, with and without a marker | w `rejected`, counted as its own subject from h; the lost state ignored |
| A `rejected` writer with no marker, with no conflict and with `v` in conflict | Counted as its own subject from the reject record's hour h in both; events before h not counted; never `none` without a lower bound |
| Reject at 12:00, marker removed, sharing withdrawn, 9 tokens at 11:00 and at 13:00 | `rejected`; 9 counted |
| Lost bind on via B with a readable reject there at 12:00, and a reject on a smaller via A at 10:00; 9 tokens at 11:00 | B's reject decides; 0 counted |
| One writer lost in two subjects | The subject with the smaller `via` in UTF-8 byte order decides; identical on projector, Mac index and reconciler |
| A full owner's subject revision whose parent exists only as a copy from a viewer or writer | Orphan; that copy discarded before orphan detection; sharing paused (§ 4.6) |
| The same subject revision digest published by two full Macs | The lower valid full owner's copy is the record; a verbatim replay by a lower-owner full Mac changes the selected child (§ 13.2) |
| Subject revisions in the feed of an unavailable importer | Skipped (A6) |
| A conflicted `via` with an applied set naming one of the conflicting records, versus an empty applied set | With it: that decision applied; without: legacy facts before the earliest conflicting hour, writers held; identical on projector, Mac index and reconciler for the same state records |
| An applied `reject` for w2, then a conflicting w2 `bind` at H = 12:00; `v` has 100 tokens after 12:00, w2 has 200 after 12:00 | § 9.3 row (b): `v` unbounded, w2 still `rejected` and counted as its own subject; group 300 tokens; days from the earliest conflict hour partial |
| One writer's two `reject` tips for `v` at different hours, no `bind` tip, empty applied set | § 9.3 row (c) between rejects: `v` unbounded; the writer held; days from the earlier hour partial; "Move conflict" |
| A writer bound by a contract whose `device` head is not verified at this snapshot | Its events held from the contract's `start`; the legacy subject's days from H partial; no writer-subject record written |
| Legacy subject withdrawn after a contract | Legacy facts drop out of non-final days; the writer's events from `start` stay in the group under the writer's UUID, bucketed in the legacy zone its state record states |
| Bound writer with sharing on | Writer not a separate subject in the group scope; counted once; one device card |
| A writer that appeared as its own device and was bound later, some of its days already final | Frozen device records stay under its UUID; non-final days move under the legacy subject; one card: the legacy subject's records plus the writer's earlier records, labelled |
| One malformed `usage_legacy_hour` in a head | That record ignored; the rest of the head visible; stream `current`; coverage check fails for that subject |
| One malformed `usage_summary_day` in a head | Stream `current`; the manifest never matches; readers show "Updating", then stale after 1,200 s at that head; the previous result stays |
| Backfill half done | Each batch visible as it lands; the importer's own usage keeps updating; days from `forwarded_through` to today `partial` |
| Coverage `backfilling` with `forwarded_through` set and `fact_count` 0; another device has a complete day on the same day | The state record carries the unknown range; no day record for that subject; the other device's record stays `partial: false` in its device scope; a range with no day records reads as no known usage, history incomplete |
| Sharing on, coverage not yet visible (or both times `null` while `backfilling`) | History unknown (`not_started`); no figure presented as complete or zero; group total labelled |
| Coverage visible, revision 1 not yet | History unknown (`revision_missing`); state record written; group total labelled |
| A correction to an old hour during catch-up | `pending` covers it; those days partial until forwarded |
| An active device resets its `usage` collection to zero records | It stays in `inputs` |
| A revoked device with no contribution | Left out of `inputs`; accepted by A7 |
| A day becomes final | Frozen while all its detail is in the index; `final: "frozen"`; the index then expires its detail and nothing changes |
| The projector Mac is off for a week across a day's freeze point | Its index keeps the detail until the day is frozen; a day it had published is frozen unchanged; a day it never published is computed from what remains with `late` |
| A frozen day gains forwarded legacy facts, or a full device corrects its row for it | Amounts unchanged; `regenerate` with `new_history` or `correction` |
| A frozen day gains facts from a subject that was not in its scope snapshot, and separately from one that was | Group record `regenerate` with `scope_change` for the first, `new_history` for the second; amounts unchanged |
| A device record that did not exist when the day froze is generated for it (also after a takeover) | The new record frozen by the first-finalisation rules (`late` when its detail may be gone); the existing frozen group record unchanged and not recomputed; nothing generated on or before `unrecoverable_through` |
| A subject whose legacy history is in frozen days is withdrawn | Those device records and the group records of the same tool and day `unavailable`, zero, partial; non-final days recomputed without it |
| A writer `own` with events, then sharing enabled for its producer, one of its counted days already final, the two subjects in different zones | Non-final days: writer held, days partial; the frozen day keeps its snapshot with `regenerate` and `awaiting_link`, never combined with legacy facts; after confirmation non-final days are counted under the legacy subject with the same H and relabelled in its zone |
| A custom selection over final days | "Cannot be computed", never zero |
| Takeover after some days became final, one with a negative deduction (two fulls at 100, deduction 100, writer 20) | Inherited unchanged at 120 from this Mac's accepted copy or the predecessor's verified records |
| Takeover after the predecessor was off across some days' freeze point | Those days frozen from the inherited records unchanged, without `late` |
| Takeover with no verified copy of the predecessor's result | No record for days final at the start of the term; `unrecoverable_through` set; later days computed |
| Takeover by a Mac that rejected the parent's last manifest under A7, or by a new Mac that accepted none | `predecessor_manifest` names the parent's last manifest that passes A8 apart from A7; final days inherited from its verified records |
| The predecessor manifest has Linux at head 100, the taking-over Mac accepted head 130 | `required_inputs` names 130; a first manifest built at head 110 is rejected by every reader, a new iPhone included |
| The same head with different hashes in those two manifests | Takeover refused as a conflict |
| A publication split into five commits, stopped after the third | Readers keep the last accepted result and show "Updating"; no corruption error; stale after 1,200 s at that head; a new device waits; after restart the projector continues |
| The coverage commit that marks a storage pause is refused after a `complete` coverage | Other devices keep showing complete through the published watermark and claim no gap; the importer reports the pause |
| Restore after a withdrawal | Coverage `backfilling` with a new `snapshot_sequence`; readers show importing and awaiting republication until the next manifest carries the subject |
| A producer whose ledger holds no due facts, or only `out_of_bounds` ones | Backfill finishes with `forwarded_through` set; history `complete` or `gap`, never unknown |
| A ledger fact dated two hours ahead of the forwarder's clock, nothing else changing | Forwarded on the first publisher run after it becomes due |
| A forwarding `507` during backfill, then resume | Coverage stays `backfilling` with a `storage_limit` gap (`history_reason` `storage_limit`), never `gap`; after resume the same `snapshot_sequence` and `forwarded_through`, the gap removed in the first accepted commit, no fact skipped |
| A subject with an unknown range of five days and usage on two of them | Partial device and group records only for those two tools and days; no zero-amount record for the other days; the state record carries the range |
| A legacy subject with a selected revision that contributes nothing | State `time_zone` `null` |
| The active price table changes between the calculator's entry and its last priced amount | Run fails with a pricing mismatch; nothing published; the previous result stays |
| A frozen day whose counted writer leaves the roster, becomes unavailable, is held, or only moves subject; an applied handoff that leaves every current applied set; detail that expires | `scope_change` for the writer gone from the roster, the unavailable and the held writer and for the departed handoff; nothing for the move or the expiry; a newly counted writer or handoff is also `scope_change` |
| Two model names that differ only in Unicode normalisation | Two models, ordered and merged by UTF-8 bytes |
| A day whose `tokens` sum overflows, and one whose `ledger_tokens` would overflow but is `null` | First: run fails naming, among all offending records, the one with the least id in UTF-8 order (a device record before the group record); second: no failure, because the rows of a ledger already known to be `null` are not accumulated |
| A frozen day on which a member's fact moves to another hour off that day | `regenerate` with `correction` |
| A withdrawal that lands on a late freeze, and on the first run after a takeover | Records that become final in that run from the reference are `unavailable` with `withdrawn`, as already-final ones are |
| A device id twice in the calculator input; two trusted sets for one importer and subject | First: run fails; second: the higher head's set is used |

### 12.3 Fault injection

Besides the faults in the stage acceptance criteria of § 11 (a definite
`507`, a timeout, a crash between the Relay's acceptance and the journal, an
upgrade from 1.12, a takeover behind its floor):

- Claim arrives before any manifest; manifest before its last day records.
- A publication interrupted after some batches, then continued by the same
  Mac after a restart.
- Two full Macs take over the same parent concurrently, online and in two
  partitions.
- A reader receives an older input head after a newer one (A7).
- The projector is revoked mid-publication: its claims, checkpoints,
  revisions and decisions stay readable on every device, new ones included;
  readers keep the last accepted result; a takeover proceeds from the tip.
- A takes over, then B, then A again: the checkpoint at each epoch keeps the
  earlier term's floor and inputs.
- A deposed Mac comes back online: it does not resume publishing and offers
  Take Over; its old records stay until the user removes them.
- A Mac with local evidence but no visible claim: it offers recovery mode and
  writes a `restart` only after confirmation; a new iPhone rejects a restart
  result behind its checkpoint.
- The derived index is deleted and rebuilt while a subject is
  `check_failed`: the trusted set survives in `usage_legacy_trusted`, and the
  result is unchanged; with the sync database reset too, history unknown
  (`coverage_missing`) until a head verifies.
- The importer is revoked mid-backfill with a complete `last`: the forwarded
  part counts; days from `forwarded_through` on are `partial`
  (`importer_revoked`). With a `complete: false` `last`: history unknown on
  every reader.
- Partitioned takeovers write different handoff decisions for one producer:
  after convergence the subject is frozen in conflict, not silently changed.
- A new iPhone joins with no cached result; a Mac reinstalls.
- A claim record missing, duplicated with another body (rejected by head
  rules), or naming a parent that never arrives: it stays an orphan,
  publication under it stops, and nothing branches automatically.
- Withdrawal of sharing during a backfill, and withdrawal while the
  projector is offline (readers show "awaiting republication").

Invariants asserted after each run:

1. No result is shown before its manifest matches its records.
2. A reader never moves to a result built on older inputs.
3. Unknown is never shown as zero or as complete.
4. Re-syncing the same records never changes a figure.
5. On each axis, each portable id contributes at most once to the group
   result, and each `lid` at most once.
6. For each bound subject, v1 facts counted are exactly `t < H` and writer
   events exactly `t ≥ H`; no event of a held writer counts.
7. Per tool and UTC hour, forwarded facts + `excluded.out_of_bounds` equal the
   ledger's due facts, in count and in every token component (input, output,
   cache read, cache creation, reasoning, tool, total-only, request count).
   `context_size` facts are forwarded, so they are on the forwarded side.
8. For one manifest, Mac A, Mac B and the iPhone show the same integer
   micros and tokens per day label, tool and model.
9. Group records are never derived by adding device records.
10. Claim, checkpoint and handoff records are never overwritten or deleted.
11. Forwarded history is never deleted because of a handoff.
12. A frozen day's amounts never change on any later date, under any
    projector, except that a withdrawal makes them unavailable.
13. Old and new readers decide the same way about every revoked owner.

### 12.4 Mixed-version end-to-end run

One group with a 1.12.x Mac, a new Mac as projector, a new Mac as reader, the
iPhone at `a9feea36`, a new iPhone and a v1 probe uploading throughout, on a
loopback Relay (`VIBEBAR_RELAY_SOURCE`). Check that the old devices keep
working; the new Macs and the new iPhone match per day and tool for the same
manifest; the projector role moves to the second Mac and the Linux history
stays the same; a new iPhone joining from nothing matches again. Then one
real Linux host still on v1: its forwarded history reconciles with its
importer's ledger and with the reference reconciler, before and after a
takeover. This run is part of the release gate (§ 11, stage 5).

## 13. Decisions and open questions

### 13.1 Decided

Each was an open question; V1 implements the answer.

1. **Time zone of a writer subject with no v1 past.** The projector's zone
   when it first counts the writer, after § 6 step 3 has verified the
   writer's `device` head, written as revision 1 of a `writer` subject record
   and fixed from then on. The probe's own zone defaults to UTC (probe
   `docs/PROTOCOL-V2.md` lines 197–198), which would surprise most users.
2. **Request counts in day records.** No `requests` field in V1; Mac request
   counts stay detail-derived, and their range can differ from the cost
   history's. History without request detail is labelled as such, never shown
   as zero requests (§ 7.1, § 4.11).
3. **Total-only facts from tools other than Grok.** Counted in V1 as unpriced
   tokens, as the Mac counts them today, never split into invented input and
   output. The probe's v2 reader drops every total-only fact (probe
   `src/vibebar_probe/v2/local.py:198–200`); each tool's meaning is settled
   with the probe in P2 before v2 replaces v1.
4. **Facts from superseded source generations.** Kept, for parity with
   today's counting (§ 1.6); `g` is carried so P2 can decide with evidence.
   A fixture and a diagnostic cover a fact repeated across generations.
5. **First projector.** The Mac on which the user turns the feature on,
   suggesting the importer when one exists; only one Mac shows the offer at a
   time once a claim exists.
6. **Custom scope as a group policy.** The group scope is everything; a Mac
   with exclusions shows its own custom total, labelled. A shared group
   policy can come later with a new `projection_version`.
7. **Successor writer start.** Out of V1 (§ 9.4). P2 uses the probe's replay
   floor and also checks that the replayed range is covered, because a floor
   alone does not prove the old events still exist.
8. **Readers of `via` usage_hour.** No client writes them (§ 1.4). Reader
   support and the H bound stay for compatibility; § 14 documents forwarding
   as `usage_legacy_hour` instead.
9. **Takeover without the predecessor's price table.** Allowed only after an
   explicit user confirmation, with a difference report split by cause:
   full devices' own snapshots, writer and legacy repricing, new or
   corrected facts, and deduplication and attribution (A4 (e)). Only the
   parts the projector prices are repriced. Shipping price tables with
   history is later work.
10. **Freshness thresholds.** 1,200 seconds of the reader's connected time,
    for the catching-up hint (§ 7.4) and for "Updating" to turn stale (A8),
    matching the viewer's default quota stale bound
    (`docs/device-sync-collections.md` lines 147–149).
11. **A conflicted `via`.** Applied decisions stay applied: a coherent
    surviving `bind` keeps v1 bounded at its confirmed H; a coherent
    surviving set of `reject`s leaves v1 unbounded with the rejected writers
    counted as their own subjects; otherwise v1 is bounded at the earliest
    disputed `bind` hour (unbounded between rejects only) and every writer
    in the conflict is held except one with an effective `reject`. A
    rejected writer always counts as its own subject from its reject
    record's hour. Days from the earliest conflict hour are partial in all
    three (§ 9.3).
12. **What freezing covers.** Freezing applies to existing day record ids. A
    record that did not exist at the freeze is generated by the
    first-finalisation rules, never on or before `unrecoverable_through`,
    and never makes an existing frozen group record recompute. Later changes
    are told apart by a scope snapshot reference in the fingerprint:
    `scope_change` for a non-member that now contributes, `new_history` for
    a member's first facts, `correction` for changed rows already in the
    fingerprint (§ 6 step 12).
13. **Unknown days without a tool.** No synthetic tool records and no
    zero-amount partial records. The state record's `partial_from` and
    `gaps` are authoritative; `partial` is set per day, only on the
    subject's device record and the group record for a tool and day on
    which the subject itself has usage, and readers never judge
    completeness from a group record's flag alone or read an unknown range
    with no records as zero (§ 4.5).
14. **Stage order and ownership.** Stage 2 merges before stage 1. The
    calculator's decoders, revision selection and handoff validation are
    temporary and move to `VibeBarSyncKit` shared rules when stage 1 lands;
    the calculator keeps time filtering, winners, pricing, aggregation and
    freezing; the reconciler keeps its own independent decisions. One
    production entry point, `UsageProjection.run`; every new digest input is
    an object at the top level (§ 11).

### 13.3 Rulings after the stage 1 review (2026-12-24)

Settled with the three review seats and the design discussion; each is
normative until folded into its section.

1. **Superseded records, transitively (§ 4.7).** No two records a resolution
   names may be ancestor and descendant, where a resolution's ancestors are
   the records it names and their ancestors. Concurrent resolutions that
   share an ancestor and are not each other's ancestor may be named together.
2. **A pinned revision that cannot be read (§ 4.6).** Once a state record
   names a subject revision, a reader that cannot trace that revision to its
   root pauses the subject (`sharing_paused`) and keeps the stated revision,
   link, handoffs, writers and time zone in the state record; it never falls
   back to another visible root, for legacy and writer subjects alike. The
   subject resumes when the chain is readable again. Frozen days are left as
   they are while paused: a pause is not a withdrawal. A root lost for good
   stays paused in V1; replacing the importer is an explicit later operation.
3. **Oversized records (§ 4.1).** A `usage-summary` record that inflates past
   32 KiB is isolated like any malformed record; only the protocol's 1 MiB
   bound fails the head.
4. **A definite `507` (§ 8.5).** Only a `507` whose error body is
   `storage_pressure` says nothing was stored. A `507` with an empty or other
   body is an unknown outcome: the commit stays in the outbox and is resent
   byte-identical.
5. **Takeover without a verifiable predecessor (§ 4.3, § 5).** A takeover
   that cannot verify the parent's last result goes through recovery with the
   user's confirmation, and its final days are marked unrecoverable through
   the takeover; V1 does not try to prove that the parent never published.
   `required_inputs` is the per-owner maximum over the parent checkpoint's
   `required_inputs`, the verifiable predecessor manifest's inputs and the
   claimant's last accepted manifest's inputs, so a term that published
   nothing cannot lower the floor; the same head with a different hash stops
   the takeover.
6. **Fingerprints across a takeover (§ 6 step 12).** V1 publishes none. Days
   a successor inherits read as inherited and not checked against changes
   that landed between the freeze and the takeover. A per-day digest can be
   added later as an optional field.
7. **Stage 4 split.** Five pull requests: (A) input snapshot, accepted
   result and run-state persistence, with the manifest, its records and the
   adoption mark written in one local transaction; (B) claims, checkpoints,
   the takeover floor and price confirmation, claim and checkpoint in one
   remote commit; (C) subject revisions, sharing state and handoff decisions;
   (D) batched publication, progress, acceptance and invalidation, landed
   together; (E) inheritance, cold start, recovery and the loopback run.
8. **Stage 3 additions (§ 8).**
   - The ledger records, in the transaction that upserts a fact, the tool and
     hour it left and the tool and hour it entered, with the ledger revision;
     the forwarder catches up from these dirty ranges after a backfill and
     clears a range only up to the revision it actually read. The revision
     counter alone only wakes the forwarder.
   - A part's receipt is not visibility: `imported_through`,
     `forwarded_through` and the clearing of a dirty range move only when the
     commit that completes the publication, coverage included, is
     acknowledged.
   - A `507` in the middle of re-splitting an hour whose earlier parts were
     already replaced cannot be undone by deleting the new parts. The
     forwarder rebuilds the coverage from the records the Relay confirmed,
     and where it cannot, marks the range a gap; it never leaves a `complete`
     coverage over facts that do not match its digest.
   - The journal is bound to the workspace, the publishing owner and the
     `usage` collection's reset generation. A reset collection, a left and
     rejoined workspace or a restored share starts coverage again; pausing
     sync and rebuilding the derived index do not.
   - Forwarding does not wait for the importer's own pricing scan: an
     importer with no local usage and an unready scan still forwards eligible
     facts when sync and sharing are on.

9. **`legacy_via` on a legacy subject's state (§ 4.11).** Optional lower-case
   UUID, on legacy subjects only, part of the state hash when present. A
   paused state keeps the producer it knew even with no writers left, so a
   writer whose marker has moved to another producer is classified by the new
   marker (§ 9.2) and leaves the paused subject. A state without the field is
   backfilled only when the readable revision, the handoff records it names
   and the coverage all name one producer; a present but malformed field
   isolates the record.
10. **Reading before registering (§ 11).** Adding a collection to the roster
   gives known devices a new read grant, and the store answers a new grant by
   rewinding its feed cursor to 0, so every Mac and iPhone pulls the group's
   whole feed again. Support for reading `usage-summary` therefore ships in a
   release before the one that registers it, and the cost of that full pull
   on a real group is measured before the gate opens.
11. **Breakdowns come after the first version (AQ, 2026-12-24).** The
   iPhone's analysis breakdowns (model, project folder, session, hour and
   weekday, token composition, cache hits, service tier, requests and
   failures) are produced by the same deduplicated projection and published
   with the same generation as the totals, in a stage after stage 5. They do
   not block V1; until they exist a viewer keeps computing them from the
   usage detail it holds.

12. **Stage 3 as built (2026-12-24).** Forwarding waits for the importer's
   own pass to finish instead of sharing one group of `complete: false`
   commits with it (§ 8.4): nothing is exposed early, only later. On v1 a
   probe session that was already uploaded from the old Grok store keeps that
   store as its only source, because v1 cannot withdraw a fact. Two v1
   workspaces that reuse one producer id stop new forwarding for it and leave
   a diagnostic; withdrawal still works. Known limits, to measure on real
   data before the gate opens: the coverage digest reads a producer's whole
   acknowledged index, so a round grows slowly with history (0.14 s at 24,000
   facts, 0.64 s at 300,000, debug build); one UTC hour is read whole (24,000
   facts in an hour took one 15.9 s round); a correction that moves facts
   across several hours is one group and can exceed the page budget.

13. **Price difference at a takeover (§ 5 A4 (e), § 6 step 8).** A report is
   always required before the takeover can be confirmed; what it can say is
   decided by the evidence, never by the caller. With `A` the predecessor's
   published amount, `B` the current facts and attribution at the old prices
   and `C` the same at the new prices, the price effect is `C − B` and the
   rest is `B − A`. Three levels: complete (old and new tables and enough of
   both inputs: every class of A4 (e)); price only (a verified old table and
   the current inputs: the price effect, what else can be identified, and a
   signed unattributed remainder); result only (no old table: old and new
   amounts, the range affected, the unattributed difference and why). Only a
   missing old table lowers the level; a parse error, incomplete input or a
   digest mismatch does not pass as one. An old table counts only when its
   `pricing_digest` matches. Each Mac keeps the last few resolved price
   tables it used, by digest; V1 synchronises none. Final days are never
   repriced, and a change in unpriced tokens is shown.
14. **The floor a result must meet is the whole chain's (§ 4.10, § 5 A8).**
   Readers check it, not only the writer. The floor for a result under a
   claim is, per owner, the highest `required_inputs` over that claim's
   checkpoint and every ancestor claim's checkpoint; the same owner at the
   same head has the same hash across them, and the omissions § 4.4 allows
   still apply. It is part of accepting a result (A8), not of choosing the
   chain, so a writer that left out its parent's floor stays the chosen
   authority and simply cannot have a lower result accepted. A reader that
   has not yet read an ancestor's checkpoint, or a revoked source's last
   head, does not know the floor: it waits, and keeps the last accepted
   result. A new device therefore reaches the same answer as one that saw
   every earlier result.
15. **Only an orphan claim is visible (§ 5 A2–A3).** The default is to wait,
   keeping the last accepted result and saying what is missing. An orphan
   stops an `initial` but proves no amount and no floor. After a complete
   drain with nothing left to read (no paging, roster verified, key packets
   held, no payload awaiting redecoding, no local read error) the user may
   choose to start the statistics again; they are told what cannot be
   verified, through which day final results cannot be recovered, which
   sources can be regenerated, and that devices holding the old result may
   keep it for a while. No timeout turns waiting into a restart. If the old
   chain appears later, control does not move on its own: it is a conflict
   the user resolves (A12), and a projector that had stepped down does not
   resume writing.
16. **Stage 4C invariants.** A decision moves only by a new explicit
   decision (a pinned root is not replaced on a failed read; an observed
   withdrawal is lifted only by a restore that names it; a fixed H changes
   only through a valid resolution). Every signature is preceded by a check
   of the operator's standing and of the exact object the confirmation was
   shown for (workspace, device, claim digest, subject revision digest,
   handoff tips and marker evidence, operation). A withdrawal is safe without
   the remote tombstone: once observed and stored locally, nothing of that
   consent generation is built or signed again.
17. **Stage 4D invariants and shape.** The only unit that takes effect is one
   complete, verified result. Signed, sent, acknowledged and adopted are four
   states, and a definite refusal is kept apart from an unknown outcome.
   A plan that stopped being valid signs no new business commit; settling the
   outcome of an old commit and advancing the old plan use different entry
   points with different conditions. The publisher is three independent
   dimensions, not one enum: a persisted phase (idle, planned, writing
   records, manifest pending, verifying, adopted, retired), a transport state
   read from the outbox (clear, unresolved, refused for storage), and an
   eligibility derived each round from the control records. Ordinary new
   usage lets the running plan finish and schedules the next; an authority
   change, a withdrawal, a bound attribution change or a stale price
   confirmation stops it. Each round runs in one order: workspace and roster,
   the exact outcome of what is in the outbox, progress from acknowledged
   heads and receipts, authority and consent, invalid plans and storage
   refusals, the next allowed write, then verification and adoption. It is
   verified by a small reference model explored exhaustively, the same event
   sequences run against the implementation with a controllable Relay, and
   seeded long random runs on the loopback Relay, with one liveness rule:
   once network, storage, authority and consent settle, an eligible plan
   reaches adopted or an explicit manual recovery in finitely many steps.
18. **The forwarder before it merges.** Stage 3's journal gets a state table
   (which states may complete the incomplete head, who owns it, what a
   restart handles first) and a small crossed model test: withdrawal, a
   definite or an ambiguous `507`, a complete or incomplete head, a page
   boundary and a crash. The restructuring into explicit state types follows
   the merge.
19. **Sharing consent is its own record (§ 4.6, replaces the `sharing` flag as
   the authority).** A grant generation G is created by the decision that
   turns sharing on: the legacy root creates G1, a restore creates the next.
   `usage_summary_consent` records live under
   `withdraw/<subject>/<grant>` and `restore/<subject>/<grant>`. Any eligible
   full Mac may withdraw G, in its own record space, whatever subject
   revision it had seen; every withdrawal of G closes the same generation.
   Only the fixed importer restores, once per G, naming one verified
   withdrawal of G; the restore's digest is the next generation. A restore
   whose named withdrawal cannot be read is not accepted: sharing stays
   paused for missing evidence. A late withdrawal of G does not touch a later
   generation. A reader that receives the whole chain at once adopts the
   latest valid generation directly. While G is closed, the writing side
   refuses a subject edit. A reader rejects an edit only on evidence it can
   check: the edit's own owner had already published a withdrawal of G
   earlier in its stream. Any other edit that arrives late is ordinary
   configuration; no edit ever reopens sharing.
20. **A withdrawal takes effect locally first.** On confirmation the Mac
   writes the withdrawal intent and the closed latch for (workspace, device,
   subject, root, grant, operation) in one local transaction, before any
   network, catch-up, flush, authority or restart-conflict check. From then
   on nothing of that generation is built or signed here, and after a restart
   the latch is loaded before any forwarding runs. Applying a feed page that
   carries a withdrawal sets the latch in the same transaction, so a build
   never depends on some reader having resolved consent. The intent is
   retried against the same grant only: satisfied once any withdrawal of G is
   verified, finished once G was restored, never moved to a later
   generation. A new device identity does not inherit an old intent.
21. **Record identity is separate from revision depth.** A subject revision's
   id is `subject/<subject>/<revision>/<operation-id>`; the operation id is
   made and stored once per user action, a retry keeps it, a replanned
   action gets a new one. Two branches may hold the same revision number.
22. **One settlement for every `usage-summary` envelope.** Settling answers
   only whether a signed envelope landed: committed, definitely refused,
   displaced (a verified different commit at that head), unknown, or waiting
   for evidence. An unknown envelope is kept; it is never dropped because the
   business reason for it lapsed. What happens next is the operation's own
   policy (claim, subject decision, handoff decision, withdrawal, projection
   batch, projection manifest): resend the same bytes while its evidence
   holds, otherwise stop pushing it. V1 adds no Relay call for an atomic
   cancel, so an envelope whose evidence lapsed and whose outcome stays
   unknown freezes that owner's `usage-summary` outbox until evidence or an
   explicit recovery settles it; another full Mac can take the statistics
   over. A blocked collection blocks only itself: other collections and the
   heartbeat keep going. Stage 4D uses this entry point and adds no second
   resender; its journal says which plan an envelope belongs to, and a plan
   that lapsed signs nothing new but does not clear the outbox.
23. **A confirmed handoff is durable evidence (§ 9.2, § 9.3).** Resolution
   order: the contract already confirmed, then whether readable decisions
   continue it, then a valid resolution, and only then unconfirmed markers
   and other tips. A lost decision keeps its (writer, H) and is marked as
   awaiting evidence; a remaining readable bind is never promoted over it and
   a changed marker never moves H. The state carries the binding's content
   (via, subject, writer, hour, start, decision digest, authority claim), and
   an immutable `binding/<subject>/<decision-digest>` receipt, published by
   the projector that applied the contract, lets a new device reach the same
   (writer, H). Reconfirming a lost decision creates such a receipt for the
   same writer, H and kind and nothing else. A receipt also carries the
   decision's depth and the tips it superseded, so a later resolution may
   cite the receipt where the decision itself is unreadable. The state keeps
   a list, ordered by writer: at most one bind and one reject boundary per
   writer, within the existing writer cap. With no decision, receipt or
   verifiable state the answer is recovery, not a guess. A conflict exists
   only when one writer's tips disagree on binding or hour, or two writers
   hold valid binds; a resolution must cite a set that meets this, and may
   change an adopted contract only if that contract is in the set. Confirming
   a decision binds the marker's content (writer, via, hour, eligibility),
   not the writer's device head. When two v1 workspaces share a producer, a
   new bind by that producer is refused and nothing is cut off by `via`
   alone.
24. **A writer root names its claim; adoption checks continuity (§ 4.6, § 5
   A8).** A writer's revision 1 carries `authority_claim`: a structurally
   valid claim published by the same owner, at or before the root in that
   owner's stream. A claim that later loses does not void the root; a root
   already pinned is not replaced. A result is adopted only if, besides
   authority, completeness and the floor, it continues every pin: a pinned
   root that became unreadable may appear as paused with its context kept,
   never swapped for another root or left out; a contract and a closed
   generation carry over the same way. The pins (root, last verified
   revision, legacy identity, accounting zone, grant, binding evidence) are
   stored apart from the displayed result, so a lost accepted row means
   recovery, not a first start. Adoption re-checks the feed mark, the
   previous manifest, the pins and the local latch and writes the result,
   the adoption mark and the pins in one transaction; every business
   signature compares the adopted manifest too.

25. **Stage 4D shape (refines item 17).** The publisher is a persisted plan
   that can be interrupted and continued; each run advances one verified
   transition, and every remote write goes through the common settlement of
   item 22. Phases kept on disk: planned, writing records, manifest pending,
   verifying, adopted, retired (idle is the absence of a plan; retired is
   final, and a new term gets a new claim digest and plan id). The transport
   dimension is derived: clear, unresolved (a pending envelope, which must be
   told apart by owner: this plan, a retired plan, another control operation,
   unknown), or refused for storage, which needs its own persisted stop
   because a definite refusal empties the outbox. A run and a plan are
   separate records; the plan persists its target payloads, so a restart
   resumes the same target without recomputing, and re-splitting batches after
   a `507` never changes the target. The acknowledgement transaction that
   clears the outbox also stores the batch receipt for the plan. Retry
   eligibility for a projection envelope is judged from the evidence that
   plan depends on, not from equality of the whole `usage-summary` head, and
   missing evidence is kept apart from evidence that definitely lapsed. A new
   term rebuilds the owner's real day and state mirror before its first
   publication and removes business records outside the target, never
   immutable control evidence. A published but not yet adopted result keeps
   its own fingerprints; the next round waits for it to be verified, adopted
   or retired. A manifest already in flight cannot be recalled: the publisher
   stops resending and signing, settles the real outcome, and readers that
   saw the newer authority or the withdrawal refuse the old result. It lands
   as three parts: D1 the reference model, plan format and journal, with no
   business write entry; D2 transport, progress and eligibility behind a
   test-only entry; D3 the publishing loop, adoption and invalidation. No
   merged state may write statistics while withdrawal, adoption or plan
   recovery is still missing.
### 13.2 Still open

1. **Revoked inputs past the cap.** Whether to compress revoked devices'
   contributions so the lifetime cap of 96 contributing devices (§ 4.4) can be
   lifted, and in which phase.
2. **Link decisions on any full Mac.** V1 lets only the statistics Mac write
   handoff decisions (§ 4.7). Whether another full Mac should be able to
   request or record one, for a statistics Mac that runs unattended.
3. **Regenerating frozen days.** How a later version repairs a day marked
   `regenerate`, `unavailable` or unrecoverable, and whether that needs the
   frozen contributions to be published.
4. **A device revoked and enrolled again under the same id.** It is still a
   member of the old scope snapshot, so its rows on a frozen day read as
   `new_history`, not `scope_change`. Whether that needs its own rule.
5. **Fingerprints across a takeover.** Whether a later version publishes
   enough of the fingerprint for a successor to report changes that landed
   between a freeze and the takeover (§ 6 step 12). Stage 4 decides this
   together with the null `predecessor_manifest` case. Decided for V1 in
   § 13.3 items 5 and 6.
6. **Document split.** Whether to split this page during implementation into
   product and architecture, wire format, recovery, and verification pages,
   so each behaviour has one normative place.
7. **One-shot price snapshot.** V1 checks the pricing revision at the
   calculator's entry and after its last priced amount (§ 6 step 8). A true
   snapshot, and a fixed price table input for the reference reconciler
   (§ 12.1), need the pricing functions to accept a table.
8. **H for a lost writer.** A lost writer with no marker and no readable
   record starts its partial range at its first event (§ 9.2). Whether to
   record H somewhere that survives the loss so the range can start there.
9. **Verbatim replay by a lower-owner full Mac.** Because the lowest valid
   full owner's copy is the record for one digest (§ 4.6), a full Mac with a
   lower UUID that republishes an existing revision verbatim changes the
   selected child. Accepted in V1; whether a later version should pin the
   first copy.
