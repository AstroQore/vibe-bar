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
- No automatic takeover or election.
- Request detail is promised for a rolling 400 days. Older days keep the
  values the projector already published (§ 6 step 12); they are not sealed.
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

Complete history sealing into archived contributions, automatic takeover,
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
| unavailable owner | For one collection, an owner that is revoked and whose roster `last` names a `complete: false` head (§ 5, A6). Every reader treats its records in that collection as absent. |
| group view | The whole group's final result for a tool and day, `scope: "group"`. Read directly; never re-derived by adding device views. |
| device view | One subject viewed alone, before cross-device deduction (§ 6 step 11), `scope: "device"`. Device views are independent figures: two device views of one shared Cursor account each carry the account's full amount, so device views do not sum to the group view and are never drawn as shares of it. |
| custom selection | Any other set of devices, or a Mac whose own preferences exclude a device or early history. Computed on that Mac from its index (§ 7.1); viewers do not offer it in V1. |
| final day | A day label frozen by the projector two days before the earliest instant it can denote in any time zone reaches the index retention instant (§ 6 step 12). It is frozen while its request detail is still complete; the detail expires afterwards. |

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
(§ 11.1) cover each one.

| Name | Formula | Used in |
| --- | --- | --- |
| claim digest | `D("vibebar/v2/usage-summary-claim", claim)` | `previous_claim`, `authority_claim`, `predecessor_claim` |
| manifest digest | `D("vibebar/v2/usage-summary-manifest", manifest)` | `predecessor_manifest` |
| day hash | `H("vibebar/v2/usage-summary-day", day)` | `summary_digest` |
| state hash | `H("vibebar/v2/usage-summary-state", state)` | `summary_digest` |
| `summary_digest` | unpadded base64url of SHA-256 over the concatenation, in ascending id order by UTF-8 bytes, of `fields(id, day or state hash as base64url)` for every `usage_summary_day` and `usage_summary_state` record of the result | manifest, checkpoint |
| `pricing_digest` | `D("vibebar/v2/usage-summary-pricing", table)`, table as in § 4.4 | manifest, checkpoint |
| subject revision digest | `D("vibebar/v2/usage-summary-subject", subject)` | `previous`, `scope_digest`, checkpoint |
| `scope_digest` | `D("vibebar/v2/usage-summary-scope", {"subjects": [[subject, revision, revision digest or null], …]})`, sorted by subject; full devices and writers with no subject record carry revision 0 and `null` | manifest, checkpoint |
| handoff record digest | `D("vibebar/v2/usage-summary-handoff", handoff)` | `resolves`, `handoff_digest`, checkpoint |
| `handoff_digest` | `D("vibebar/v2/usage-summary-handoff-set", {"applied": [handoff record digest, …]})`, ascending | manifest |
| subject id | `"s-"` + unpadded base64url of SHA-256 over `"vibebar/v2/usage-subject"`, NUL, `fields(v1 workspace, v1 producer)` | legacy subjects |
| `lid` | unpadded base64url of SHA-256 over `"vibebar/v2/legacy-usage-id"`, NUL, `fields(v1 workspace, v1 producer, event_key)` (§ 8.2) | `usage_legacy_hour` |
| fact hash | `H("vibebar/v2/legacy-usage-fact", fact)`, the fact object as forwarded | `facts_digest` |
| `facts_digest` | unpadded base64url of SHA-256 over the concatenation, in ascending `lid` order, of `fields(lid, fact hash as base64url)` | coverage |
| `head_hash`, `marker_hash` | `H` of the named head, as V2 § 6 names a head | manifest, handoff, checkpoint |

UUIDs inside `fields` are lower-case text. Labels added by this page:
`vibebar/v2/usage-summary-claim`, `/usage-summary-manifest`,
`/usage-summary-day`, `/usage-summary-state`, `/usage-summary-pricing`,
`/usage-summary-subject`, `/usage-summary-scope`, `/usage-summary-handoff`,
`/usage-summary-handoff-set`, `/usage-subject`, `/legacy-usage-id`,
`/legacy-usage-fact`.

### 4.2 Collections and grants

| Kind | Collection | Written by | Read by |
| --- | --- | --- | --- |
| `usage_summary_authority` | `usage-summary` | the claiming full Mac | full, viewer |
| `usage_summary_checkpoint` | `usage-summary` | the claiming full Mac, with a takeover claim | full, viewer |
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
recovery (V2 § 4, § 4.1). The roster wire does not change.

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
| `predecessor_manifest` | 43-char digest or `null` | `takeover`: manifest digest of the last manifest the claimant accepted from the parent's publisher under the parent claim. `restart`: the last manifest the claimant accepted from any authority. `null` if it accepted none, and always for `initial` |
| `roster_version` | integer ≥ 1 | A roster version the claimant verified in which it is `full` and `active` |
| `reason` | `"initial"`, `"restart"` or `"takeover"` | `"initial"` and `"restart"` only with epoch 1; `"takeover"` only above it. `restart` is an epoch-1 claim made after earlier statistics were lost with an unavailable owner (A3) |
| `created_at` | integer | The claimant's clock; display only, never compared |

Validation: owner equals `publisher`; the publisher's entry is `full` in the
reader's roster and `active` in `roster_version`; `roster_version` is not
above the reader's newest verified version; the parent rule above holds; a
`takeover` claim, and a `restart` claim whose `predecessor_manifest` is not
`null`, has a valid `usage_summary_checkpoint` at `checkpoint/<epoch>` from
the same owner (§ 4.10). A claim from a device revoked since then stays
valid (§ 5, A6), unless its owner is unavailable in `usage-summary`.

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

Identifier `manifest`, one per publisher, replaced by each publication. An
earlier term's manifest therefore does not survive the same Mac becoming
projector again; the checkpoint (§ 4.10) keeps what a later check needs.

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
| `handoff_digest` | 43-char digest | § 4.1, over the handoff records applied (§ 9.2); `{"applied": []}` when none |
| `time_zones` | object, at most 96 entries | Subject id → IANA time-zone identifier used to bucket that subject's writer or legacy facts: its selected subject revision's `time_zone`, with one exception. A writer with an effective `bind` (§ 9.2) that is counted under its own UUID because its legacy subject's selected revision has `sharing: false` is listed with the legacy subject's `time_zone`, not its own writer-subject zone, so its day labels never move again (§ 6 step 11, § 9.2) |
| `scope_digest` | 43-char digest | § 4.1, over the group scope (§ 6 step 11) with each subject's selected revision |
| `summary_digest` | 43-char digest | § 4.1, over every day and state record of this result |
| `day_count` | integer ≥ 0 | Number of `usage_summary_day` records in this result |
| `state_count` | integer ≥ 0 | Number of `usage_summary_state` records in this result |
| `generated_at` | integer | The projector's clock; display only |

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

The cap. 96 bounds the readable devices that contribute: active devices plus
revoked devices whose history is part of the result. Revoking a device that
contributed does not free its entry, so over a group's lifetime at most 96
devices can ever have contributed usage; past that the projector stops
(below). Compressing revoked inputs is later work (§ 13.2). A legacy
subject's history arrives through its importer's `usage` records, so it needs
no input entry of its own; the importer's head covers it.

Size. An input entry is about 150 bytes of canonical JSON and a
`time_zones` entry about 115 (a 45-character subject id and a zone of up to
64 bytes); at 96 of each the manifest is about 26.4 KB, under the 32 KiB
bound. These are estimates: the bound is enforced on the real canonical
encoding. The projector never publishes a manifest whose canonical encoding
exceeds 32 KiB or whose `inputs` or `time_zones` would exceed 96 entries: it
keeps the previous result, stops publishing and reports "Group too large for
shared statistics" on that Mac. No record carries that condition, so other
readers see the catching-up hint once their inputs move ahead (§ 7.4). The
same check runs before it happens, on a new client: turning unified
statistics on, approving a new device and taking over each compute
the canonical size of the next manifest and checkpoint with the would-be
inputs and refuse with that message when a bound would be exceeded. A
protocol vector covers a manifest at exactly 96 + 96 entries with
maximum-length zones.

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
produce the same digest. The § 11.1 vectors include a table and its digest.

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
  "handoff_digest": "GGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGGG",
  "time_zones": {"s-SSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSS": "Asia/Shanghai"},
  "scope_digest": "HHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHH",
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
| `sources` | array of distinct strings, ascending | Which contributions are in the figure: `full_snapshot`, `writer_hour`, `legacy_hour`, and `archived_day` when the day is final and part of the figure is carried forward rather than recomputed from request detail (§ 6 step 12) |
| `partial` | boolean | True when a subject in this record's scope has an unknown contribution on this day: history not yet forwarded, a known gap, a failed coverage check, a writer waiting for a link decision or held by a conflict, or a final day the projector could not carry forward (§ 6 step 11, § 8.7) |

Group totals are read from group records. A reader never adds device records
to get a group figure. A day with no usage in a scope and no unknown
contribution has no record. A day on which a subject's contribution is
unknown always has a record in that subject's device scope and in the group
scope, with zero amounts if nothing is known yet and `partial: true`, so an
unknown day is never shown as a zero or as an absent day (§ 8.7 says which
days). Where the unknown range itself is unknown (history unknown, § 8.7), no
day can be marked; the subject's state record says so instead (§ 4.11).

The validator also checks that the sum of a day's inputs fits: a projector
whose day total would exceed the amount bound does not publish that record;
it keeps the previous result and reports the overflow, like a size bound.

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
  "partial": false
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

Selecting a revision. A reader collects the valid revisions of a subject and
walks from the selected revision 1 through selected children; the last one
is the selected revision. Among children of one parent, a withdrawal wins over
every other child (the lowest owner UUID among withdrawals if several);
otherwise the lowest owner UUID wins. Losing children and their descendants
are ignored and shown on Macs as a subject conflict.

Concurrent revision 1. Two Macs can both write revision 1 for one legacy
identity, for example two Macs that each hold that producer in a v1 ledger.
The winner is fixed once: when the subject first enters a published result,
the projector takes the revision 1 with the lowest owner UUID among those it
holds, and from then on keeps the chain rooted there (it is bound by
`scope_digest` and carried by takeovers in the checkpoint's `subjects`,
§ 4.10); a revision 1 that arrives later never replaces it, so the subject's
time zone never changes. A Mac reader takes the chain whose digests reproduce
the accepted manifest's `scope_digest`, and the lowest owner UUID when it has
accepted none. The losing chain is shown on Macs as a subject conflict naming
its Mac; its owner's forwarded facts are never counted, because the selected
chain's `importer` is another Mac; that Mac stops forwarding the producer and
keeps its records until the user clears them there.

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
| `decision` | integer ≥ 1 | 1 for a first decision; 2, 3 … only for a resolution (§ 9.3) |
| `resolves` | array of at most 16 handoff record digests | Empty exactly when `decision` is 1. A resolution names the conflicting records it sets aside |
| `marker_head` | integer ≥ 1 | The writer's `device` head number at which the marker was observed |
| `marker_hash` | 43-char digest | `H` of that head |
| `recorded_at` | integer | Display only |

Validation, which does not depend on the selected claim chain: the owner is
the publisher of some claim that passes A1 (on any branch, revoked or not,
but not an unavailable owner, A6), and `authority_claim` is the claim digest
of one of that owner's valid claims; `writer` matches the identifier;
`sequence` 1 requires `previous_writer: null` and `start` equal to `hour`; a
record with `decision` ≥ 2 must name in `resolves` at least two valid records
for the same `via` with lower `decision` that disagree on `binding`, `writer`
or `hour`, so a fixed H is never replaced except to settle a real conflict.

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
| `snapshot_sequence` | integer or `null` | The ledger's `last_sequence` when the current backfill began (the first one, or the one after a restore, § 8.8) |
| `imported_through` | integer or `null` | The `last_sequence` whose facts are all forwarded or excluded |
| `forwarded_through` | UTC hour or `null` | Defined from the ledger scan, not from forwarded facts. During `backfilling`: every due ledger fact with `t` before this hour is forwarded or counted as excluded; facts at or after it may not be forwarded yet. Backfill runs in hour order, so this advances with each commit, whether the hours examined held eligible facts, only `out_of_bounds` facts or none. `null` before the first commit. When the backfill finishes it is the hour after the newest due ledger fact examined (forwarded or excluded), or the hour after the forwarder's clock at that moment if the ledger held no due fact for this producer; afterwards it only moves forward, to the hour after the newest due fact forwarded or excluded |
| `pending` | array of at most 16 `{"from", "to"}` | Hour ranges (Unix seconds, `from` inclusive, `to` exclusive) in which the ledger holds new or corrected facts not yet forwarded, below `forwarded_through`. Adjacent ranges merge; past 16 entries the last widens to cover the rest. Empty when none |
| `first_t`, `last_t` | integers or `null` | Earliest and latest forwarded `t` |
| `fact_count` | integer ≥ 0 | Facts currently forwarded for this producer, `context_size` facts included and `out_of_bounds` facts not (they are never forwarded). `fact_count + excluded.out_of_bounds` = the ledger's due facts for this producer. V1 never deletes forwarded facts because of a handoff (§ 9.5), so no handoff term enters this identity |
| `facts_digest` | 43-char digest | § 4.1, over exactly the `fact_count` forwarded facts |
| `excluded` | `{"out_of_bounds": n}` | Ledger facts not forwarded. Classes decided from the facts themselves (`context_size`) or from a contract (`after_handoff`) are not counted here; the difference report computes them (§ 8.6) |
| `gaps` | array of at most 16 `{"from", "to", "reason"}` | Known missing ranges. `from` and `to` are Unix seconds, `from` inclusive and `to` exclusive; `from` is `null` only for `before_first_sequence` (start unknown), `to` is `null` only for an open-ended gap (`storage_limit` while forwarding is paused, § 8.5; `v1_stuck` while ongoing). Reasons `before_first_sequence`, `out_of_bounds` (the hour of each excluded fact; adjacent hours merge, and past 16 entries the last entry widens to cover the rest), `v1_stuck`, `storage_limit` (§ 8.5) |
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

An immutable copy of what a takeover was checked against, because the
predecessor's `manifest` is one overwritable record per publisher and does
not survive that Mac becoming projector again (A then B then A). Identifier
`checkpoint/<epoch>`, written by the claimant in the same `complete: true`
commit as its `takeover` claim at that epoch, or as its `restart` claim when
that claim names a `predecessor_manifest` (then `predecessor_claim` is the
`authority_claim` of that manifest), never overwritten or deleted. An
`initial` claim has none.

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `authority_claim` | 43-char digest | Claim digest of the claimant's own claim at this epoch |
| `predecessor_claim` | 43-char digest | The parent claim's digest; equals the claim's `previous_claim` (for a `restart`, see above) |
| `predecessor_manifest` | 43-char digest or `null` | Equals the claim's `predecessor_manifest` |
| `projection_version`, `pricing_revision`, `pricing_digest` | as in § 4.4, or `null` | Copied from that manifest; `null` when it is `null` |
| `inputs` | array, at most 96, of `{"owner", "head", "head_hash"}` | That manifest's inputs without `observed_through`, sorted by `owner`; empty when it is `null` |
| `subjects` | array, at most 96, of `[subject, revision, revision digest]` | The legacy and writer subject revisions that manifest applied (the ones its `scope_digest` covers, full devices omitted) |
| `handoffs` | array, at most 96, of handoff record digests | The handoff records that manifest applied (its `handoff_digest` set), ascending |
| `scope_digest`, `summary_digest`, `day_count`, `state_count` | as in § 4.4, or `null` | Copied from that manifest, so a successor can verify the predecessor's day records it carries forward (§ 6 step 12) |
| `created_at` | integer | Display only |

The claimant recovers `subjects` and `handoffs` as the candidate sets whose
digests reproduce the predecessor manifest's `scope_digest` and
`handoff_digest`; conflicts are rare and the candidates few. Validation:
owner equals the claim's publisher; the digests match the claim; the array
bounds hold; a reader that holds the predecessor manifest with that digest
checks that `inputs`, `scope_digest`, `summary_digest` and the counts equal it.
At the bounds the canonical encoding is about 26 KB (96 inputs of about
110 bytes, 96 subjects of about 100, 96 digests of 46), under 32 KiB; the
size check of § 4.4 covers it and a vector covers the bound.

```json
{
  "schema": 1,
  "kind": "usage_summary_checkpoint",
  "id": "checkpoint/2",
  "authority_claim": "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC",
  "predecessor_claim": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
  "predecessor_manifest": "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
  "projection_version": 1,
  "pricing_revision": "2026-12-01-a",
  "pricing_digest": "DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD",
  "inputs": [
    {"owner": "0a000000-0000-4000-8000-00000000000a", "head": 913,
     "head_hash": "EEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE"}
  ],
  "subjects": [["s-SSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSS", 1,
                "MMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMMM"]],
  "handoffs": ["NNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNNN"],
  "scope_digest": "HHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHHH",
  "summary_digest": "IIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIIII",
  "day_count": 1840,
  "state_count": 1,
  "created_at": 1797994900
}
```

### 4.11 `usage_summary_state`

Per-subject status, so that every reader, viewers included, can say what a
figure does not contain without reading legacy kinds. Identifier
`state/<subject>`, one per legacy subject and per writer in the roster
(bound, unbound, held or waiting), written by the projector with each
publication and covered by `summary_digest` and `state_count`. A legacy
subject here is any subject with a selected revision, and also any subject
id that a readable coverage record names when no readable revision exists
for it (§ 6 step 2). Full devices have none; their health comes from device
state (V2 § 9).

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `subject` | subject id or writer UUID | Matches the identifier |
| `history` | `null` or one of `"complete"`, `"importing"`, `"gap"`, `"unknown"`, `"check_failed"`, `"withdrawn"` | Legacy subjects only (§ 8.7); `null` for a writer |
| `history_reason` | `null` or one of `"importer_unavailable"`, `"subject_unavailable"`, `"coverage_missing"`, `"not_started"` (for `unknown`), `"storage_limit"` (for a paused `importing`), `"importer_revoked"`, `"v1_stuck"`, `"out_of_bounds"` (for `gap`) | Why `history` is `unknown`, paused `importing` or `gap`, the first that applies in this order; `null` otherwise. § 8.7 defines each. Readers show it without reading coverage or the roster |
| `earlier_missing` | boolean | True when the coverage has a `before_first_sequence` gap: history before the importer's first v1 sequence is not held and no day can be marked for it (§ 8.7) |
| `link` | one of `"none"`, `"own"`, `"waiting"`, `"bound"`, `"rejected"`, `"conflict"`, `"needs_recovery"` | § 9.2: `none` no marker; `own` a writer counted as its own subject; `waiting` a marker awaiting a decision; the rest as named |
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
record only after the Relay acknowledged the commit that carries it.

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
authority. A claim whose parent is not on the selected path is an orphan:
ignored and reported as a conflict. A claim becomes an orphan for every
reader when its parent's owner becomes unavailable in `usage-summary` (A6).
The Mac that owns such a claim sees this, stops publishing under it and offers
to claim again: on the user's confirmation it takes over from the current tip
by A4, which makes the new claim a sibling of the lost parent, or writes a
`restart` (A3) when no valid claim is left, and keeps the orphaned claim as a
record. Until then cold-start devices wait (A9).
*Prevents:* readers disagreeing about the projector given the same records,
and a revoked projector's claim winning over the takeover that replaced it.

**A3. Creation.** When no valid claim is visible, a full Mac writes epoch 1
when the user turns unified statistics on there, but only when it has drained
(V2 § 7) and every other owner's `usage-summary` head it holds is complete,
unavailable owners (A6) aside. An active owner whose head is `complete: false`
may be mid-publication with claims not yet visible, so the Mac shows "Waiting
for shared statistics to recover" and creates nothing; "no claim visible" is
never read as permission while such a head exists. If that owner never
completes (an offline Mac), the user can revoke it, which makes it
unavailable, and then turn statistics on. If a v1 probe is selected for totals
on some Mac, the app suggests that importer as the first projector.

Earlier statistics. Setting unavailable owners aside can hide a group's whole
claim history: a projector that held the only claims and was revoked
mid-publication takes them with it. The Mac therefore decides whether the
group already had statistics from signed data every drained device holds:
some owner that is unavailable in `usage-summary` has a roster `last` naming
a `usage-summary` head numbered 1 or higher (it wrote there), or this Mac has
itself adopted a result (`usage_summary_adopted`, § 7.1). If neither holds,
it writes an `initial` claim. If either holds, it does not create epoch 1
silently: it shows "Previous shared statistics were lost with a removed Mac"
and writes a `restart` claim at epoch 1 only after the user confirms. The
restart names the last manifest this Mac accepted, if any, in
`predecessor_manifest` and carries a checkpoint built from this Mac's local
copy of that manifest (§ 11.2), so its first result must dominate those
inputs for every reader, new iPhones included (A8). It must also dominate,
by A4 (d), every input this Mac can see. *Residual:* a restarting Mac that
never accepted a result has no predecessor to name; then only A7 protects
readers that accepted the lost result, and a new device accepts the
restart's first result with nothing to compare it to. An unavailable owner
that wrote only subject revisions also counts as earlier statistics; the
cost is one extra confirmation.
*Prevents:* two Macs silently publishing competing first results, a cold
device restarting statistics over a history it cannot see yet, and a lost
claim history being replaced by a fresh epoch 1 without anyone noticing.

**A4. Takeover.** Only an explicit user action on a full Mac writes a
successor claim. Before writing it the Mac (a) is `active` and `full`, (b)
has drained the feed, (c) holds the current authority's last accepted
manifest, or knows there is none, and names it in `predecessor_manifest`,
(d) has verified, for every input of that manifest and for every input of the
last manifest this Mac itself accepted from any authority, a `usage` head at
least as high (equal head numbers with equal hashes), unavailable owners and
revoked owners with no contribution (§ 4.4) aside, (e) holds the same
`pricing_digest`, or the user confirmed that the result will be repriced with
this Mac's table after seeing a difference report split by cause (full
devices' own snapshots, writer and legacy repricing, new or corrected facts,
deduplication and attribution), and (f) passes the size check of § 4.4.
Until (d) holds the button reads "Catching up". The new claim is the selected
chain's tip + 1, naming the tip, and is committed together with its checkpoint
(§ 4.10).
*Prevents:* a new projector replacing today's figures with last week's, a
Mac behind the result it already showed taking over, and silent repricing on a
change of Mac.

**A5. Concurrent claims.** Two claims on one parent resolve by A2. The losing
Mac sees it lost, stops publishing manifests, day and state records, and
shows the conflict. It keeps its claim record. If a late branch changes the
selection, the new authority's result is still subject to A7, so a reader
never replaces its result with one built on older inputs.
*Residual:* two users in two partitions can both take over; the result
converges once both are online. This is eventual convergence, not global
mutual exclusion.
*Prevents:* flapping between two results and regression to older data.

**A6. Revocation and unavailable owners.** A claim's validity is judged at
the roster version it names, so revoking its publisher does not void it or
revive an earlier epoch. A revoked current authority can no longer publish
(the Relay rejects its commits, V2 § 11); readers show its last accepted
result as stopped and offer takeover on any full Mac. A revoked owner is
verified at exactly its roster `last` (V2 § 4), and the Relay holds only an
owner's newest state (V2 § 6), so every device that has drained holds that
signed head and its `complete` flag (`streams.verified`, `SyncStore.swift:545`).

- Its `last` head for a collection is `complete`: its records there stay
  readable to every device, including one that joins after the revocation
  (`SyncViewer.usageDays` and the Mac index already read revoked owners).
- Its `last` head for a collection is `complete: false` (revoked
  mid-publication): the owner is *unavailable* in that collection. Every
  reader treats all of its records there as absent, including records it
  still holds visible from an earlier complete head, because a device that
  joins later can never obtain them. This is decided from the signed head,
  the same for every reader.

Consequences: an unavailable owner's `usage-summary` claims, checkpoints,
subject revisions, handoff records and results are absent everywhere; its
`usage` is not an input (§ 4.4) and readers drop its contribution, including
old readers that hold it. Unavailability is decided per collection, and a
legacy subject depends on two: its coverage and facts in the importer's
`usage`, and its revision 1 in the importer's `usage-summary`. Either loss
makes the subject history unknown, never absent: an importer unavailable in
`usage` leaves no visible coverage (`importer_unavailable`); an importer
unavailable only in `usage-summary`, typically a projector-importer revoked
mid-publication, leaves readable coverage and facts whose subject has no
readable revision (`subject_unavailable`). In the second case the subject
stays in the group scope with a state record, its legacy facts are not
counted (no readable revision gives the consent or the time zone), and every
reader labels the group total as not including that history (§ 6 step 2,
§ 7.3). The importer is revoked in both cases, so nobody can rewrite its
revision 1 in V1; the subject waits for P2's change of importer, or for the
user to clear it. Handoff records lost with an unavailable projector are
handled by § 9.2. Readers that had
accepted that owner's result keep showing it as stopped until a successor's
manifest passes A7 and A8; a device with no accepted result shows "Waiting for
shared statistics" (A9), never zero.
*Prevents:* a removed Mac's high epoch either blocking the group forever or,
if filtered out, letting an older epoch's stale result return; and old and
new readers deciding differently about the same revoked device.

**A7. Input watermark.** A reader accepts a manifest only if, for every input
of the last manifest it accepted (from any authority), the new manifest has
the same owner with a head at least as high, and with an equal head the same
`head_hash`. An owner may be absent from the new manifest only when it is
unavailable in `usage` (A6) or is revoked with no contribution (§ 4.4); the
reader shows the dropped owner as a diagnostic. Otherwise it keeps the
accepted result, marks it stale and shows "Waiting for the statistics Mac to
catch up". Input growth is bounded by § 4.4.
*Prevents:* a takeover, a late branch or a restored old Mac moving figures
backwards, and two different states sharing one head number, without
freezing the group forever on an owner that legitimately left.

**A8. Manifest acceptance.** Besides A7, a manifest is accepted only when its
owner is the current authority, `authority_claim` is that claim's digest, the
owner's `usage-summary` head is `complete`, `day_count` and `state_count`
match the owner's visible day and state records and `summary_digest` matches
them, and `projection_version` is one the reader supports. A newer
`projection_version` keeps the accepted result and asks the user to update.
The check fails closed: one day or state record a reader cannot decode (a
validator returned `nil`) makes the counts or the digest disagree, the
manifest is not accepted, and the previous result stays on screen, marked
stale, until a corrected publication. Macs also recompute `handoff_digest`,
`scope_digest` and `time_zones` from the records they hold and report a
mismatch as a diagnostic; it does not block display. A manifest under a
`takeover` claim, or under a `restart` claim that has a checkpoint (A3), must
also dominate, by A7's rule, the inputs of that claim's
checkpoint (§ 4.10), which every reader can read from the claimant itself.
This lets a reader with no accepted result (A9) enforce the rule that a new
publisher's statistics take effect only when its inputs are not behind the
previous manifest's, which A7 alone enforces only for readers that accepted
that manifest.
*Prevents:* half-published results, leftover day records from an earlier
publication, results of an algorithm the reader does not know, and a
takeover's first result going backwards for a new device.

**A9. Cold start.** A device with no accepted manifest accepts the first one
that passes A8; A7 has nothing to compare. If only a revoked authority's
result exists, it is shown as stopped. If none exists, the device shows
"Waiting for shared statistics" and never zero. A cold-start Mac that sees
claims whose parents it cannot see (orphans) waits for recovery: it neither
takes over from an orphan nor creates epoch 1 (A3).
*Prevents:* a newly paired iPhone or a reinstalled Mac reporting an empty
history as a real zero.

**A10. Deposed publisher.** A Mac that is no longer the authority keeps its
claims and checkpoints. As soon as it sees a successor claim to its own claim
in a complete visible head, on any branch, it deletes its `manifest` in one
`complete: true` commit, so nothing of its old result can be accepted if
that successor later becomes unavailable and its own claim is the tip again
(a new device then waits instead of accepting a superseded result). Once a
successor's manifest passes A8 on that Mac, it deletes its own day and state
records with ordinary tombstones. Every commit of this clean-up, and every
`usage-summary` commit that carries no new result (a claim, a checkpoint, a
subject revision, a handoff record, a run closed after `507`, § 6 step 14), is
`complete: true`, however many commits the deletion takes: readers take
results only from the authority, so a partly deleted old result is harmless,
and an open `complete: false` run would put this Mac's claims at risk of
becoming unavailable with it (A6). It never resets `usage-summary`, because a
reset deletes everything below the base, claims included (V2 § 6). A Mac that
has seen a successor to its claim never publishes under its old claim again,
even if that successor later becomes unavailable and its own claim is the
chain's tip once more; it offers Take Over instead. *Residual:* a deposed Mac
that was offline for the whole life of a successor that then became
unavailable never saw it; it is the legitimate tip for every reader, and its
next manifest is judged by A7 against what readers accepted from the lost
successor.
*Prevents:* storage growth from old results, loss of the claim history, a
deposed Mac silently resuming, and a superseded result being accepted as
current by a new device.

**A11. Old clients.** Only a client that implements this page can claim or
take over. A 1.12.x Mac that revokes the projector leaves the authority
vacant; new clients show that and offer takeover (A6).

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
   subject, head, head_hash, coverage, facts)`, in its sync database beside
   `usage_summary_frozen` (step 12), not in the derived index. Each match
   replaces the row with the facts as decoded (the forwarded objects, which
   step 3 onwards need for H, bucketing and pricing) and the coverage payload.
   The table survives a deletion and rebuild of the derived index (§ 12.3) and
   is lost only with the sync database itself (leaving the group, a reset of
   this Mac's sync state). A projector that has no row for a subject whose
   current coverage does not verify (the row was lost, or a taking-over Mac
   never had one) has no trusted set: the subject's history is unknown with
   reason `coverage_missing` (§ 8.7) until a head verifies, and no day is
   marked.
2. **Validate and select.** Records that fail § 4 are ignored. Each subject's
   selected revision is found by § 4.6. Legacy facts count only from the
   device in the `importer` field of that revision; no other Mac's copy fills
   in for it in V1. Legacy facts of a subject whose selected revision has
   `sharing: false` are ignored. A readable coverage record whose subject has
   no selected revision at all is not counted either, but it is never dropped
   silently: the subject id it names joins the group scope as history unknown,
   with a state record, and the group total is labelled as missing that
   history (§ 7.3). The reason is `subject_unavailable` when the coverage
   owner is unavailable in `usage-summary` (A6), so its revision 1 is gone for
   every reader, and `not_started` otherwise (its revision 1 is not visible
   yet, for example still in an open run; the importer writes revision 1
   before its first forwarding commit, § 8.1). Coverage from a Mac that is not
   the selected revision's `importer` (a losing concurrent revision 1, § 4.6)
   is ignored as before. Withdrawal drops
   only the legacy facts: a writer bound to that subject keeps counting its
   events from `start`, under the writer's own subject (step 11).
3. **Handoff bounds.** Classify every writer by § 9.2. A legacy fact of `via`
   counts only when `t < H` of its effective contract; a bound writer's event
   counts only when `t ≥` its record's `start`; a writer counted as its own
   subject because of an unlinked or rejected marker counts from its marker
   hour; writers that are waiting, conflicting or need recovery are held and
   do not count, and their subjects get partial days (step 11). A writer's
   `usage` counts only once the projector has verified a `device` head for
   that writer: `device` and `usage` are separate heads, and the marker's
   ordering before v2 usage holds within the writer's feed, not across
   collections at a reader. No writer-subject record (§ 4.6) is created
   before this check. Excluded counts go to the difference report.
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
   `tokenTotal` (`RemoteUsageLedger.swift:691–696`).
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

    Models merge by name; the top 20 by § 4.5's order are kept and
    `models_truncated` is set when any were dropped or a full row set was
    already capped at 20.

    The group scope is every subject: every full device and every writer the
    roster lists that is not bound by an effective contract, revoked ones
    included and unavailable ones excluded, every legacy subject whose
    selected revision has `sharing: true`, with full history, and every
    subject known only from a coverage record (step 2), with no contribution
    and history unknown; such a subject has no revision, so it enters
    `scope_digest` with revision 0 and `null` and has no `time_zones` entry.
    Writers bound by
    a contract are not separate subjects in the group scope, `scope_digest`
    or `time_zones`; their counted events enter once, through the legacy
    subject. When the legacy subject's selected revision has
    `sharing: false`, its legacy facts leave the result, and the bound
    writer's events from `start` count under the writer's own subject (its
    roster UUID, with its writer-subject revision in `scope_digest` or
    revision 0 when it has none, bucketed in the legacy
    subject's `time_zone` and listed under its UUID in `time_zones`, § 4.4):
    they are v2 usage, not the history the user withdrew. The legacy zone is
    used rather than the writer's own revision-1 zone, so labels already
    published under the binding do not move. On final days (step 12) the
    legacy subject's frozen expiring part, which is exactly the bound
    writer's contribution, carries over to the writer's device record, so
    that record does not shrink to zero; the group record is unchanged apart
    from the withdrawn legacy facts. Local preferences
    (`excludedCostDevices`, `excludedLegacyDevices`,
    `DeviceSyncPreferences.swift:7–8`) do not change the group scope.

    Partial days: for each subject whose contribution is unknown on some
    days (§ 8.7 for legacy history; § 9.2 for held writers), the projector
    writes a device record and a group record for each such day, with zero
    amounts when nothing else is known and `partial: true`.
12. **Final days.** Let R be the index retention instant, the start of the
    current UTC hour minus 400 days (`SyncUsageIndex.swift:194`); the index
    deletes request detail with `ts < R` (`:248–257`). The earliest instant a
    day label D can denote is D 00:00 in UTC+14, which is 10:00 UTC on the day
    before D. A day label is final once R is within two days of that instant
    (R ≥ that instant − 48 h). Freezing therefore happens while all of the
    day's detail, in every zone, is still in the index: the earliest event
    that can carry label D expires only when R passes that instant, two days
    later. Each day value is split into a non-expiring part (full-device day
    rows as published, and counted legacy facts) and an expiring part (writer
    contributions and the step-6 deductions, per model). The projector keeps
    the expiring part of every record it publishes in a local table
    (`usage_summary_frozen`, in its sync database). On the run in which a day
    becomes final it recomputes that part from complete detail one last time,
    stores it and stops recomputing it. If that run comes so late that R has
    already passed the label's earliest instant (the Mac was off for more than
    two days), detail may be gone, not through this Mac's index (below) but
    because publishers delete their own `usage_hour` parts at the same age (§
    1.7); the projector then freezes the part it stored at its last
    publication instead of recomputing, and marks the day partial if it stored
    none. Afterwards it uses the stored part, recomputes the non-expiring part
    as usual, clamps each field and model at zero, and adds `archived_day` to
    `sources`. The same inputs therefore give the same total for a final day
    on any later date, and no expiring value is ever computed from detail that
    has started to expire.

    The two-day margin covers a projector that runs late and the clock
    difference between it and the publishers. Its own index must never expire
    detail first, because the index runs on the same Mac and may run before
    the projector: on the projector Mac the index's retention instant is the
    earlier of R and the earliest instant of the oldest day label that is not
    yet final in `usage_summary_frozen`, so detail stays until the projector
    has frozen every label it can fall in (a few days longer than today).
    Other Macs keep today's retention.

    A taking-over Mac has no such table. It seeds it from the predecessor's
    result: preferably from its own locally stored copy of the result it
    accepted (§ 11.2), when that copy's manifest digest equals the
    checkpoint's `predecessor_manifest`; otherwise from the predecessor's day
    records that verify against the checkpoint's `summary_digest` (§ 4.10).
    For each final day in that result it seeds the expiring part as that
    record minus its own non-expiring part; where a field would go negative,
    or no verified copy exists, it marks the day partial instead of shrinking
    it or re-adding duplicates. Custom selections have no frozen part and
    mark every final day "detail expired", from the same threshold. Complete
    sealing of history is later work.
13. **States.** For every legacy subject and every writer the projector
    writes a `usage_summary_state` (§ 4.11) from steps 1–3 and § 8.7.
14. **Publish.** Compare each record with what the projector last published
    and send only changes and deletions, with the manifest last. If the
    changes fit one commit (the publisher's 2 MiB batch budget,
    `SyncUsagePublisher.swift:14`) they go in one `complete: true` commit.
    Otherwise every commit but the last is `complete: false`; readers keep the
    previous state on screen until the final complete head (V2 § 6,
    `SyncStore.swift:545–547`). The manifest's `summary_digest` covers the
    exact day and state set, so a reader detects any leftover or missing
    record. If the Relay refuses a commit with a definite `507` (§ 8.5), the
    projector never completes the run with the new result, and it does not
    leave the run open either: while its `usage-summary` head is `complete:
    false`, none of its claims, subject revisions or handoff records written
    later become visible, other Macs see an incomplete head (A3), and a
    revocation in that window would make every control record it owns
    unavailable (A6). When acknowledged commits of the run left the head
    `complete: false`, it closes the run at once with one `complete: true`
    commit that only deletes: the day and state records this run newly added,
    and nothing else. A commit that only deletes never grows stored bytes and
    is always accepted (V2 § 8). If the run had only added records, the old
    result is whole again and stays valid. If it had also replaced or deleted
    records, those changes stay, the old manifest's `summary_digest` no longer
    matches the visible set and A8 fails closed: readers that accepted the
    previous result keep it, marked stale; new devices wait. The Mac reports
    "Shared statistics could not be saved: shared storage is full" (on this
    Mac only, § 7.4), writes no further result until space is available, and
    then republishes from the acknowledged state. Control records written
    while the result is refused go in their own `complete: true` commits and
    are tiny; if one is refused too, the user action that wanted it reports
    the same message. Deleting a deposed result (A10) is likewise always
    accepted.

The reference reconciler (§ 12.1) implements steps 2–13 independently.

## 7. Readers

### 7.1 Mac

Reads, through the kernel's `SyncUsageSummary` reader (§ 11.2): claims,
checkpoints and subject revisions from every owner, paged by kind; handoff
records from the publisher of any valid claim; and the manifest, day and state
records only from the current authority. Request lists, the activity slots
and the quota-forecast activity keep reading request detail from
`usage_remote_events`; legacy facts are not listed as requests in V1, and a
subject whose state says `request_detail` is `none` or `partial` is labelled
"No request detail for imported history" instead of showing zero requests.

Switch-over:

1. Until this Mac has accepted a first manifest it keeps today's path
   (`publishedDeviceTotal` from `SyncCostAuthority.contribution`), with the
   replacement fix of § 9.5 applied.
2. On the first accepted manifest it records adoption in sync-store metadata
   (`usage_summary_adopted`, the workspace id) and switches every shared
   surface at once: the Overview total and peaks, device cards
   (`deviceSyncOverview`), Usage and MCP `usage.summary` day totals, and MCP
   cost readers that use the adjusted projection today
   (`docs/device-sync-collections.md` lines 423–433). The group total comes
   from group records, device cards from device records, subject labels from
   state records.
3. After adoption it never falls back automatically. If the authority goes
   vacant, its manifest fails A7 or A8, or the feed is unreachable, the Mac
   keeps the last accepted result, from a local copy (§ 11.2), and marks it
   stale. Leaving the group clears adoption.
4. A custom selection is computed on this Mac from its index with the same
   steps as § 6 (the code is shared) and labelled as computed here. A Mac
   whose preferences exclude a device or a device's early history treats its
   all-devices view as a custom selection.
5. Surfaces that read local evidence today stay local: the mini window, menu
   bar, reset forecast, E-ink, local MCP `cost.snapshot` and `cost.history`
   (`docs/device-sync-collections.md` lines 450–457).
6. Withdrawal seen before republication: when the selected revision of a
   subject has `sharing: false` but the accepted result's state record for it
   does not say `withdrawn`, the Mac marks that subject's device view and the
   group result "Awaiting republication after sharing was turned off" instead
   of showing the old Linux numbers as current. It cannot fix the group total
   by subtracting the device view, because the two are deduplicated
   differently. The reverse after a restore (§ 8.8): when the selected
   revision has `sharing: true` but the accepted state record says
   `withdrawn`, the subject shows "Importing history" and the group result
   "Awaiting republication after sharing was turned on" until a manifest
   carries the subject again.

### 7.2 iPhone

Reads the same records through `SyncViewer.usageSummary()`, with the same
owner rules as the Mac: claims, checkpoints and subject revisions across
owners by kind, handoff records from any valid claim's publisher, manifest,
day and state records from the authority only; each kind paged within 32 KiB
(§ 4.2). It keeps no request index and no price table.

- Before adoption it uses `SyncViewer.usageDays()` as today. The first
  accepted manifest switches it; adoption and the last accepted result live
  in the kernel store, so a relaunch shows them before the network answers.
- The total, trend, heatmap, tool and model lists come from group records.
  The device list comes from device records and is labelled per device, not
  as shares of the total (`UsageReport.swift:177–188` currently computes
  `byDevice` fractions of the range total and must change). A legacy
  subject's name comes from its subject record, its status from its state
  record. The withdrawal rule of § 7.1 item 6 applies.
- Widgets keep reading the snapshot; a subject name in a widget is marked
  privacy-sensitive like other device and project names.

### 7.3 States shown

Four things are shown separately, never folded into one label: when the
statistics were generated ("Updated <time>", from `generated_at`); whether the
statistics are catching up with newer device data (§ 7.4, a hint, not a
completeness claim); source health (a writer, importer or full Mac online,
offline or reporting a stuck v1 upload, from device state, V2 § 9); and
history completeness (the state records). Device views are drawn as
independent per-device figures; no surface draws them as parts of a whole
that sum to 100 %.

| State | Mac | iPhone |
| --- | --- | --- |
| No claim yet | Today's figures; on a full Mac an offer to turn unified statistics on | Today's figures |
| Waiting for recovery (A3, A9) | Today's figures, "Waiting for shared statistics to recover" | Today's figures, same note |
| Claim, no accepted manifest | Today's figures, "Preparing shared statistics" | Today's figures, same note |
| Before adoption, a v1 machine bound to a writer | Today's figures, which hold that machine's usage only before H: the v1 copy is cut at H (§ 9.5) and the writer is not yet counted (§ 1.1). The machine shows "Moved to v2: usage from <H> appears with shared statistics" | Today's figures (no Linux history before adoption) |
| Accepted, current | Unified figures, "Updated <time>" | Same |
| Catching up | Unified figures, "Updated <time>", "Catching up with newer device data" | Same |
| Stale | Last accepted figures, "Not updated since <time>" and why, from what this device can read: statistics Mac offline or revoked (roster and device state), a newer manifest rejected (A7, A8: waiting for inputs, or newer format). Only on the statistics Mac itself also "storage full" or "group too large", which no record carries | Same text, without the two reasons only the statistics Mac knows; takeover only on a Mac |
| History importing | The subject shows "Importing history through <forwarded_through>"; its unknown days are partial. With `history_reason` `storage_limit`: "History sharing paused: shared storage is full" | Same, from the state record |
| History gap | `partial` days marked; the subject shows "History incomplete" with the gap ranges and the reason (`importer_revoked`, `v1_stuck`, `out_of_bounds`) | Same, from the state record |
| Earlier history missing | `earlier_missing`: "History before <first import> is not held by the importing Mac"; no day is marked | Same, from the state record |
| History unknown | The subject shows "History not available yet" with `history_reason`: first import not started (`not_started`), coverage missing (`coverage_missing`), importing Mac removed mid-update (`importer_unavailable`), or sharing record lost with a removed Mac (`subject_unavailable`); no day is marked because the range is unknown, and its figures are never presented as complete. The group total is labelled "Does not include all history of <name>" while any subject is in this state | Same, from the state records |
| History check failed | The subject shows "History could not be verified"; last trusted history kept, days after it partial | Same |
| Awaiting republication | § 7.1 item 6 | Same |
| Waiting to be linked | The writer's usage is held; the subject shows "<writer> says it replaced <machine> from <H>: confirm on the statistics Mac"; on that Mac, Confirm and Reject | "Link waiting: confirm on a Mac" |
| Move conflict | The subject shows the competing writers or hours and, on the statistics Mac, a Resolve action | "Move conflict: resolve on a Mac" |
| Needs recovery | A new writer names a machine whose bound writer was revoked; its usage is held (§ 9.4) | Subject marked |
| Group too large | "Group too large for shared statistics" on the projector, and on any new client that runs the size check before an action (§ 4.4); elsewhere the last accepted figures go stale or show the catching-up hint | Catching-up hint or stale, as above |
| Authority conflict | Banner with the competing Macs and a Resolve action (a takeover from the chosen Mac) | "Statistics conflict: resolve on a Mac" |

### 7.4 Freshness

A result is stale when the authority is revoked or not `current` (V2 § 9),
or when the reader has rejected a newer manifest (A7, A8). On the projector
Mac itself it is also stale when that Mac reports storage full or group too
large; no record carries those two conditions (the projector cannot publish
while they hold), so other devices see only their effect: the authority stays
`current` while its inputs move ahead, which the catching-up hint below
reports. Catching up is a separate hint: for
an input owner, a timer starts when the reader first verifies a `usage` head
newer than the one the accepted manifest names, and runs only while the reader
is connected. The hint shows once any timer passes 1,200 seconds (twice the
device interval). It clears only when a manifest is accepted whose input head
for every owner with a running timer is at least the head that started that
timer. A busy group, whose inputs change every few minutes, therefore does not
flap: each accepted manifest that covers the heads seen before it resets the
timers, and a new head arriving later starts a new timer from zero. Neither
the hint nor its absence proves that the history is complete; the state
records say that.

## 8. History forwarding

### 8.1 Who forwards

The importer: the full Mac whose `RemoteUsageLedger` holds the producer and
on which the user enabled history sharing for it. Enabling writes the
subject's revision 1 (§ 4.6) with this Mac's current time zone and the v1
machine's alias as `name`, which the user can edit before confirming, and
`importer` set to this Mac. Only that Mac forwards that producer, for as long
as it is the selected revision's `importer`; V1 has no action that changes the
importer. A revoked importer's records stay as its roster `last` left them
(readable when that head is complete, absent when it is not, A6). Another Mac
that holds a later v1 ledger for the same producer (after a v1 Core rotation)
cannot take over forwarding in V1; it shows that the producer is already
shared by the importer.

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

The kernel change (§ 11.2): when `send` receives a definite `507`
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
   be refused too: then the pause and the reason are kept locally only, the
   Mac reports "History sharing paused: shared storage is full", and the
   projector keeps treating the subject by its last visible coverage (whose
   state is then not `complete` for the newer data, so the unknown days stay
   partial).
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
  - `subject_unavailable`: a readable coverage record names a subject that
    has no selected revision because the coverage owner is unavailable in
    `usage-summary` (§ 6 step 2, A6);
  - `coverage_missing`: sharing is on but the importer has no visible
    coverage record for the producer (it cleared its whole `usage`
    collection with `disable()`, `SyncUsagePublisher.swift:101–112`), or its
    coverage does not verify and the projector holds no trusted set for it
    (§ 6 step 1);
  - `not_started`: the first forwarding commit has not arrived, the coverage
    is `backfilling` with both `first_t` and `forwarded_through` `null`, or
    coverage is visible but revision 1 not yet (§ 6 step 2).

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
that revision on the projector ignores the subject's legacy facts (§ 6
step 2), and readers mark the old figures as awaiting republication until it
does (§ 7.1 item 6). The importer deletes its forwarded records with
tombstones when it sees the revision and sets its coverage to `withdrawn`;
another Mac cannot delete them for it. A bound writer's v2 usage is not
withdrawn (§ 6 step 11). Copies a device already stored cannot be recalled
from that device, and old clients keep what they cached. Only the importer can
restore sharing, by a revision whose parent is the withdrawal. A restore
starts a fresh backfill: the importer moves its coverage from `withdrawn` to
`backfilling` with a new `snapshot_sequence` (the ledger's `last_sequence` at
the restore), `forwarded_through` `null`, no facts, and forwards the history
again from the start in hour order (§ 8.3, § 8.4). Readers show the subject
as importing and the group result as awaiting republication until a manifest
carries the subject again (§ 7.1 item 6).

### 8.9 Retention

`usage_legacy_hour` does not follow the 400-day `usage_hour` rule
(`SyncUsagePublisher.swift:136–147`, `SyncUsageIndex.swift:194, 248–257`).
In V1 a forwarded fact stays while sharing is on, whatever its age; the index
must not expire `usage_legacy_facts` by age. Facts are removed only by
§ 8.3's cases. A fact that the importer's ledger keeps but that is older
than 400 days at the first backfill is forwarded like any other, so a
long-running probe's history does not start partially expired.

Writer events and cross-device duplicate evidence do expire at 400 days in
the index (§ 1.7). V1 promises a rolling 400 days of request detail. The
projector freezes a day's expiring part two days before any of that day's
detail can expire, and on the projector Mac the index keeps detail until the
projector has frozen it (§ 6 step 12); older days then keep the frozen
values, marked `archived_day`, and days a projector cannot carry forward are
marked partial. Complete sealing of history is later work.

## 9. Handoff contract

### 9.1 Fields

§ 4.7. The writer's own marker stays as the protocol defines it, in its
`device` record: `replaces: {"via", "hour"}` (`SyncUsage.swift:203–208`).

### 9.2 Classification and decisions

A marker is valid when its device is an active `source` that writes `usage`
(a writer, V2 § 4.1), `via` is a UUID, `hour` is a valid UTC hour, and the
projector (or Mac reader) has verified the writer's `device` head (§ 6
step 3).

Effective decision. For one `via` and one `writer`, take the valid handoff
records with `sequence` 1. A record is superseded when a valid record with a
higher `decision` names it in `resolves`, or names a record that supersedes
it. If all records that are not superseded agree on `binding` and `hour`,
that is the effective decision for the pair; if they disagree, the pair is in
conflict. A `via` is in conflict when one of its pairs is, or when more than
one writer has an effective `bind` for it.

Each valid marker (writer `w`, `via` `v`, hour `h`) is then classified; the
same rules run on the projector, in the Mac index, for custom selections and
in the reference reconciler, from the same records and, for a conflicted
`via`, the same applied set (§ 9.3), so the result does not depend on arrival
order:

| Case | `link` state | What counts |
| --- | --- | --- |
| No legacy subject of `v` with `sharing: true` in the group scope | `own` | `w` is its own writer subject from `h` (`t ≥ h`); `v`'s legacy facts are in no shared result. A writer that names a v1 producer nobody shares is never held forever |
| Effective `bind` for `(v, w)`, `v` not in conflict | `bound` | The contract: H = `h`; legacy facts of `v` for `t < H`, `w` for `t ≥ start` |
| Effective `reject` for `(v, w)` | `rejected` | `w` is its own writer subject from `h`; the marker does not bound `v` |
| A legacy subject of `v` with sharing on, no effective decision for `(v, w)`, no other writer bound to `v` | `waiting` | `w` is held; legacy facts of `v` count without an upper bound; days from `h` on are partial for the subject |
| Another writer has the effective `bind` for `v` and is active | `conflict` | `w` is held while its marker names `v`; the bound writer keeps counting |
| The bound writer of `v` is revoked and `w` is a different writer naming `v` | `needs_recovery` | `w` is held (§ 9.4) |
| `v` in conflict | `conflict` | § 9.3 |

Records lost with an unavailable owner (A6). Handoff records live in the
projector's `usage-summary`, and a legacy subject's revision 1 in the
importer's; a projector-importer revoked mid-publication takes both. The
table above then never falls back silently:

- Handoff records gone, legacy subject still selected (a different importer):
  the writer is `waiting`, so it is held and its days are partial; it does
  not become `own`. When the checkpoint of a takeover (§ 4.10) names handoff
  digests that no longer resolve to a readable record, the statistics Mac
  shows "A confirmed link was lost with a removed Mac: confirm again" for
  that writer. Confirming writes a new `decision` 1 record with H = `h`,
  the same hour, because the marker is unchanged.
- Legacy subject gone too (`subject_unavailable`, § 8.7): its legacy facts
  are not counted at all (§ 6 step 2), so counting the writer as `own` from
  `h` cannot count any hour twice, and holding it would hide v2 usage that is
  fully verifiable. The writer is `own`; the subject's state says history
  unknown, and the group total is labelled as missing that history (§ 7.3).

Decisions. In V1 every binding is confirmed by the user, because no writer
has pairing-time approval until P2. The projector writes a `bind` or `reject`
record with `decision` 1 only when the user confirms or rejects the link on
that Mac, after it showed the writer, the machine and the hour. When the user
enables sharing on the importer for a producer that a counted writer already
names (the writer was `own` until then), the writer becomes `waiting` and the
app asks for the decision at once: on the importer if it is the statistics
Mac, otherwise on the statistics Mac. Once bound, the writer moves under the
legacy subject with the same H, its marker hour, so nothing it counted from H
is counted twice and nothing before H is taken from the legacy history.

Waiting retracts. While the writer is `waiting`, its usage, which the group
total already counted under its writer subject, is held: it leaves the group
total and the writer's device view until the user decides, and every day from
`h` through the current day is published `partial` for the legacy subject and
the group. The app says so when the user enables sharing ("<writer>'s usage
from <h> is held until you confirm the link") rather than letting the total
drop silently. Final days keep their frozen values (§ 6 step 12).

Bucketing after binding. Every event of the writer from H on is bucketed in
the legacy subject's `time_zone`, not only events after the binding: the
binding time is not part of any record, so a rule based on it could not give
the same labels on every projector. Its writer-subject record stays, unused.
Days that are not final are recomputed under the legacy labels, so where the
two zones differ, published day labels move. Final days (§ 6 step 12) are
not recomputed: the group record keeps its frozen values and labels, the
writer's own device records for final days stay as published, marked
`archived_day` (the only device records of a subject outside the group
scope), and the legacy subject's device records for those days do not gain
them. After a withdrawal the writer keeps the legacy zone (§ 4.4,
§ 6 step 11).

The contract is the binding. No subject revision is written for it; the
legacy subject's `writer` field stays `null` (§ 4.6). A fixed H is never
changed: a record with `decision` ≥ 2 is valid only as the resolution of a
real conflict (§ 4.7).

### 9.3 Conflicts

A conflict never takes the minimum or the maximum. It freezes and reports.
Handoff records are evidence that stays: a record written on a claim branch
that later loses is still valid (§ 4.7), so a late branch that brings a
different decision freezes the subject instead of silently replacing a fixed
H.

One rule decides a conflicted `via` everywhere: on the projector, in the Mac
index, for custom selections and in the reference reconciler. It is a pure
function of the records plus one explicit input, the applied set: the handoff
records applied by a reference manifest. For the projector the reference is
its own last published manifest, or after a takeover its checkpoint's
`handoffs` (§ 4.10), or nothing. For a Mac reader, its index and its custom
selections, it is the manifest this Mac accepted, whose applied set it
recovers as the candidate set that reproduces that manifest's
`handoff_digest` (as § 4.10 recovers a checkpoint's), or nothing before
adoption. The rule, while `v` is in conflict:

- if the applied set contains a still-valid record for `v` that is among the
  conflicting ones, that record's decision is applied, unchanged;
- otherwise no decision is applied: `v`'s legacy facts count for `t` before
  the earliest `hour` among the conflicting `bind` records, and every writer
  involved is held.

Either way, every day from the earliest conflicting hour through the current
day is partial for the subject and the group, and the subject shows "Move
conflict" with the writers and hours involved. Two paths with the same
records and the same applied set give the same result whatever the arrival
order (§ 12.2); a Mac's custom view and the group record differ only when
their applied sets differ, which happens only before that Mac accepts the
manifest that applied the decision. Nothing is deleted (§ 9.5), so the
resolution loses no data.

The user resolves on the statistics Mac by choosing one decision; the
projector writes it with `decision` one higher than the highest it holds for
that `via` and names every record it sets aside in `resolves`. A conflicting
record that arrives later and is not named makes the `via` conflict again,
to be resolved the same way.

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
| Mac index | Applies § 9.2 from the records it holds: `via` records and legacy facts only `t < H` of an effective contract, a bound writer only `t ≥ start`, an `own` or `rejected` writer from its marker hour, `waiting` and `needs_recovery` writers held, a conflicted `via` by § 9.3's rule with this Mac's applied set, and v1 unbounded where no contract applies. The result does not depend on arrival order. This replaces the `min()` at `SyncUsageIndex.swift:211` and adds the writer lower bound beside `eligible` (`:185–187`) |
| Mac old path | `costContribution` returns replacements from effective contracts on both branches, so `RemoteUsageLedger.costSnapshots` cuts at H (`:551–552`) before adoption too. Replacements are read from the index independently of cost authority. Writer events still reach no total on this path (§ 1.1), so before adoption a bound machine's usage from H is in no total; § 7.3 and § 10.2 state this, and the cut ships with the projector (§ 11.7), not before it |
| Projector | Re-checks every bound in § 6 step 3 regardless of what publishers did |
| Viewer | Applies nothing itself; it accepts only results whose manifest passes A8, and `handoff_digest` names the contracts applied |

### 9.6 Meeting P2

The probe has two paths (probe `docs/PROTOCOL-V2.md` lines 26–67):

- **v1 available.** Join schedules H at the second upcoming UTC hour,
  publishes the marker before any v2 usage, keeps v1 uploading through a
  grace period (six hours by default), publishes v2 usage only from H, and
  holds H fixed once the marker is accepted (lines 28–46, 69–79). V1 handles
  each part: the marker makes the writer `waiting` (or `own`) until the user
  confirms; a confirmation before H fixes a future H and changes nothing
  until H; late v1 facts before H keep being forwarded during grace; facts at
  or after H stay forwarded and in the importer's ledger for audit, and the
  projector's bound keeps them out of the statistics; the writer's events
  count from H.
- **v1 unavailable.** When the v1 ledger or credentials are unreadable, or
  the v1 endpoint rejects the writer, the operator runs
  `migrate --from-hour` and may select the current hour or an earlier one
  (lines 48–67); legacy upload then stays stopped, with no grace period. The
  marker names a past H, and the importer may already have forwarded v1
  facts with `t ≥ H`. They stay forwarded; once the contract exists the
  projector's bound (§ 6 step 3) excludes them and the difference report
  counts them as `after_handoff`. The writer's events count from the past H.

In both paths the marker lies within the writer's `device` feed; at a reader
it can arrive after the writer's `usage`, which § 6 step 3 handles. P2 adds
pairing-time approval of the binding, a `sealed` coverage state proven
against the probe's final v1 sequence, deletion of forwarded facts at or after
H, grace reconciliation, and v1 revocation. Protocol § 14 must be revised
accordingly: it still says the probe stops v1 once its first v2 commit is
accepted (V2.md lines 555–556), which the probe no longer does.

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
Mac (`preSyncAggregations`) includes v1 usage, cut at H once a contract
exists. The old authoritative group total, which an importing Mac shows once
it has adopted a published total, never contained v1 usage (§ 1.5). The new
group total contains the Linux history and the writer from the first accepted
manifest on. A new Mac before adoption shows the old figures with the
old-path cut (§ 9.5): a v1 machine bound to a writer contributes to the
standalone figure only before H, and the writer is not yet counted (§ 1.1);
its usage from H appears once the Mac adopts the unified result, and until
then the machine is labelled "Moved to v2" (§ 7.3). Old clients keep counting
the v1 copy unbounded in the standalone figure and never count the writer.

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

## 11. Work list for V1

Land in this order. Kernel and Mac changes are in one repository but land as
separate pull requests; the Mac's publishing side ships switched off until
the release in § 11.7 turns it on.

### 11.1 `vibebar-protocol`

- § 4.1: add `usage-summary` `r` to the viewer role.
- § 6 and § 8: a definite `507` means the commit was not stored, and a writer
  may drop it from its outbox and reuse the head number.
- § 12: the `usage-summary` collection and its seven kinds;
  `usage_legacy_hour` and `usage_legacy_coverage`; the digests and labels of
  § 4.1; record-level isolation and unchanged payloads; claim chain selection
  (with the revoked-sibling rule), unavailable owners, manifest acceptance,
  the input watermark and the checkpoint.
- § 14: replace "republishes as `usage_hour` with `via`" with forwarding as
  `usage_legacy_hour`; the handoff contract (user decisions, conflicts
  freeze, no deletion in V1, bounds at every layer); the future-hour H and
  grace period the probe implements.
- Schemas for each kind, and vectors in Swift and Python for every digest of
  § 4.1 (including `previous`, `handoff_digest`, `facts_digest` and a
  non-ASCII `event_key` for `lid`), chain selection (siblings, orphans,
  revoked publisher, revoked sibling, epoch jump rejected), unavailable owner,
  manifest acceptance and watermark (exemptions, the checkpoint check, a
  malformed day failing closed), `pricing_digest` over a sample table, a
  manifest and a checkpoint at their bounds, subject revision selection
  (withdrawal wins, concurrent revision 1), handoff effective decision,
  conflict and resolution with and without an applied set, a `restart` claim
  with and without a checkpoint, and a coverage-only subject
  (`subject_unavailable`) in `scope_digest`.

### 11.2 Sync kernel (`Sources/VibeBarSyncKit`)

- `SyncCollection.usageSummary`; add it to `SyncRecord.known`, to
  `validatePayload` with the 32 KiB bound in `payloadLimit`, and to
  `SyncJoinRole.viewerGrants` as `.read`.
- `rereadUnreadable`: add `usage-summary`, scan the visible and the staged
  phase for `usage` and `usage-summary`, and raise `payloadReaderFormat`
  (§ 10.1).
- `send`: on a definite `storagePressure`, delete the outbox row if its bytes
  are unchanged, then rethrow (§ 8.5). Unknown outcomes keep today's
  byte-identical resend. Test: a refused commit followed by a smaller one at
  the same head number; a timeout followed by an identical resend.
- `SyncUsage.validatePayload`: accept `usage_legacy_hour` and
  `usage_legacy_coverage`; add both kinds to the identifier check in
  `makeCommit` (`DeviceSyncEngine.swift:946`), which also covers every
  `usage-summary` kind, and to the writer receipt list (`SyncStore.swift:821`).
- The validators for `usage_legacy_hour`, `usage_legacy_coverage` and every
  `usage-summary` kind return `nil` for any field error instead of throwing,
  and return a valid payload unchanged (§ 4.1). Existing kinds keep their
  behaviour. Fixtures: a head with one malformed `usage_legacy_hour` beside
  valid `usage_hour` and `usage_cost_day` records stays `current` with the
  other records visible; a `usage-summary` head with one malformed day record
  stays `current`, and its manifest fails A8 (§ 12.2).
- New `SyncUsageSummary`: validators, digests, chain selection (A1–A2),
  unavailable owners (A6), manifest acceptance (A7–A8), subject revision
  selection, handoff decisions. Mac and iPhone share it.
- `SyncViewer.usageSummary()`: paged kind-filtered reads with the owner rules
  of § 7.2, with `consistent` rescans; a store table for the last accepted
  manifest, day and state payloads and the adoption mark.
- Build for iOS (`AGENTS.md`).

### 11.3 Mac (`Sources/VibeBarCore`, `Sources/VibeBarApp`)

1. Index rules: the classification of § 9.2 instead of `min()` (§ 9.5); the
   writer lower bound. Replacements from effective contracts on both
   branches of `costContribution` (the old-path cut at H) land with item 4.
2. `DeviceSyncEngine.currentCollections` adds `usage-summary`.
3. Index: `usage_legacy_facts`, `usage_legacy_coverage`, handoff records,
   subjects; `usageIndexFormat` bump.
4. `UsageProjection` in `DeviceSync/`: inputs and coverage check, writer and
   legacy normalisation and pricing (pricing moved out of `RemoteUsageLedger`
   into a shared function returning `nil` when unpriced), per-axis winners and
   scope-parameterised deduction views, the Grok remainder with writer and
   legacy coverage, group and device output reusing `SyncCostAuthority` and
   `SyncTokenAuthority`, final days and the frozen table (with the index's
   retention deferral on the projector Mac), the trusted legacy sets
   (`usage_legacy_trusted`), states with `history_reason` and
   `earlier_missing`, publisher (with § 6 step 14's `507` closing commit),
   authority manager (claim, restart, checkpoint, takeover, re-claim after an
   orphaned parent, deposed clean-up in `complete: true` commits), handoff
   decisions with the applied set of § 9.3.
5. Forwarder inside `SyncUsagePublisher.publish`: the `Input` additions of
   § 8.1, the ledger revision counter, journal and recovery, parts, coverage
   with `pending`, the commit plan of § 8.4, the `507` replanning of § 8.5,
   Grok exclusion, difference report. `disable()` clears the whole `usage`
   collection (`SyncUsagePublisher.swift:101–112`), forwarded history
   included; the switch's description must say so, and the subject then reads
   history unknown (§ 8.7).
6. Readers: adoption in `CostUsageService`, device overview, Usage and MCP
   authority days; custom selections through the shared projection code; the
   withdrawal rule of § 7.1 item 6.
7. UI: unified-statistics switch, the statistics Mac and Take Over, history
   sharing per v1 machine with the consent text of § 8.8, link Confirm,
   Reject and Resolve on the statistics Mac, difference report, the states
   and the freshness hint of § 7.3–7.4. Strings come from `vibe-bar-i18n`.
8. Reference reconciler in tests and a debug menu entry (§ 12.1).
9. `docs/device-sync-collections.md`: the new kinds and reader rules.

### 11.4 iPhone (`vibe-bar-ios`)

- Move the kernel pin to the commit that contains § 11.2.
- `MobileSyncModel` reads `usageSummary()`, falling back to `usageDays()`
  only before adoption.
- `UsageReport`: group records for totals; device records as independent
  per-device figures; subject names and states; the § 7.3 states and the
  § 7.4 hint. Strings in the screen catalogs.
- Snapshot and widgets: subject names privacy-sensitive.

### 11.5 Probe (`vibebar-probe`)

- V1: no behaviour change. Add a test that a writer accepts a roster listing
  `usage-summary` and still seals only to its granted collections.
- P2: the handoff checks of § 9.6 on both probe paths, the final v1 sequence
  as evidence, and a published replay floor (§ 9.4). Verify, not change: the
  writer's retention cutoff already applies the later of the handoff floor
  and the rolling 400-day bound (`src/vibebar_probe/v2/client.py:833–834` at
  `e7e8473`; probe `docs/PROTOCOL-V2.md` lines 189–191).

### 11.6 Relay and storage measurement

No Relay change: it stores ciphertext and carries unknown collections. The
hosted workspace and per-source storage limits (V2 § 8) must leave room for
the projector's group and device views and for forwarded history, which
never expires in V1 (§ 8.9). Release gate: before the Mac side is turned on,
measure on real data, not per-fact estimates:

- from a real v1 ledger: encrypted bytes per 1,000 forwarded facts, daily
  growth, the full-backfill peak, and the extra bytes of corrections, part
  rewrites and tombstones;
- the projector's `usage-summary` for a real group, group and device views
  separately, and its peak while a deposed result and a new one coexist;
- viewer cost: the forwarded history and summary an iPhone downloads, decodes
  and stores (§ 4.2, § 8.8), its cold-sync time and memory, and the Relay's
  monthly transfer for all viewers;
- the canonical size of a manifest and a checkpoint for the group.

If device views of full devices make the projector's collection too large,
dropping them (keeping device views for writer and legacy subjects, with full
device cards on existing data) is the fallback; it needs a
`projection_version` change. If a limit binds at run time, § 8.5 and § 6 step
14 apply.

### 11.7 Order

1. Protocol text and vectors.
2. Kernel, with the iOS build.
3. Mac index rules, projector, forwarder and readers, switched off, with the
   old-path cut at H, so the release that cuts a bound machine's v1 copy is
   also the one that can count its writer once adopted. The reader fixes may
   land in earlier pull requests; they need not ship as a separate stable
   release.
4. iPhone pin and reader.
5. Release gates: the mixed-version end-to-end run (§ 12.4) and the storage
   measurement (§ 11.6). Then turn the Mac side on in a release. The single
   activation point on each device is its first accepted manifest; nothing
   changes for users before it.
6. P2 probe work after V1 is stable.

## 12. Verification

### 12.1 Reference reconciler

A deliberately naive implementation, in the Mac test target and behind a debug
menu entry. It loads every input into memory and decides each event and fact
on its own: per-axis winners by V2 § 12's ranking, coverage tests, the
coverage check, handoff classification, exclusion classes, pricing, bucketing,
account rules including the Grok remainder, final-day carry forward and
states. Its inputs are the raw full `usage_cost_day`, `usage_token_day` and
`usage_hour` records, writer `usage_hour`, `usage_legacy_hour`,
`usage_legacy_coverage`, subject and handoff records, the group scope, the
applied set of previously applied handoff decisions (§ 9.3), the frozen parts
(§ 6 step 12), the trusted legacy sets (`usage_legacy_trusted`, § 6 step 1),
`now` and a fixed price table. It may reuse wire DTOs, day formatting and the
per-model price functions (themselves checked against hand-computed amounts);
it must not reuse the index's winner columns, the `usage_*_adjusted` views,
`SyncCostAuthority.table` or the projector's aggregation. It compares its
expected group, device and state records with the published ones per day, tool
and model, in integer micros and tokens. The debug entry asks for a closed day
window on large groups and reports how many records it loaded.

### 12.2 Fixtures

Each fixture is a fixed set of synthetic records with a hand-written expected
result. Each runs with arrival order, commit splitting and page boundaries
shuffled; for the same final roster, inputs, claim chain, decisions,
previously applied decisions (the applied set, § 9.3), frozen parts, trusted
legacy sets, `now` and rules, the published result must be identical.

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
| Concurrent revision 1 from two Macs | The lower owner UUID wins when first applied; a later lower one does not replace it; the loser's facts never count |
| A withdrawal and a rename on the same parent | The withdrawal is selected |
| A restore by a Mac other than the importer | Invalid |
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
| Reject decision | Writer counted as its own subject from its marker hour |
| Conflicting markers | Held, no contract, conflict reported; Mac index result identical whichever marker arrives first |
| Two partitions bind the same producer at different hours | After convergence the `via` is in conflict; the projector keeps its applied decision; days from the earlier hour partial; a resolution record settles it |
| A `decision` 2 record with no conflict to resolve | Invalid; H unchanged |
| Writer's `usage` head verified before its `device` head carrying `replaces` | Writer events held, no writer-subject record written; once the marker arrives and is confirmed, v1 is bounded at H, with no double count in any published result |
| Past-H marker (manual path) arriving after the v1 facts for those hours were forwarded | Forwarded facts with `t ≥ H` stay forwarded and are excluded by the projector at once; `after_handoff` in the report equals them; writer counted from H |
| New writer for a producer whose bound writer is revoked | `needs_recovery`; events held; no record written |
| Legacy subject withdrawn after a contract | Legacy facts drop out; the writer's events from `start` stay in the group under the writer's UUID |
| Bound writer with sharing on | Writer not a separate subject in the group scope or `scope_digest`; counted once |
| One malformed `usage_legacy_hour` in a head | That record ignored; the rest of the head visible; stream `current`; coverage check fails for that subject |
| One malformed `usage_summary_day` in a head | Stream `current`; the manifest fails A8 (counts or digest differ) and the previous result stays on screen, stale |
| Backfill half done | Each batch visible as it lands; the importer's own usage keeps updating; days from `forwarded_through` to today `partial` |
| Sharing on, coverage not yet visible (or both times `null` while `backfilling`) | History unknown (`not_started`); no figure presented as complete or zero; group total labelled |
| A correction to an old hour during catch-up | `pending` covers it; those days partial until forwarded |
| An active device resets its `usage` collection to zero records | It stays in `inputs` |
| A revoked device with no contribution | Left out of `inputs`; accepted by A7 |
| A day becomes final | Frozen while all its detail is in the index (R two days before the label's earliest instant); its record keeps the same values and gains `archived_day`; the index then expires its detail and nothing changes |
| A day label whose detail the projector Mac's index would expire before the projector ran (Mac off for a week) | The index keeps the detail until the label is frozen; publisher-deleted parts make the projector freeze its last stored part, or mark the day partial if it has none |
| Takeover after some days became final | Seeded from this Mac's own accepted copy when it matches the checkpoint's `predecessor_manifest`, else from the predecessor's verified records; where neither works, those days partial, never shrunk |
| A writer `own` with events, then sharing enabled for its producer | Writer `waiting`: its usage leaves the group total, days from `h` partial; after confirmation counted again under the legacy subject with the same H |
| Same, writer subject and legacy subject in different time zones, one of the writer's days already final | Non-final days relabelled in the legacy zone; the final day keeps its frozen group values and labels, and the writer's archived device record stays |
| Legacy subject withdrawn after a contract, the writer having earlier had its own zone | Writer counted under its UUID, bucketed and listed in `time_zones` with the legacy zone; final days' writer part carried over to its device record |
| Restore after a withdrawal | Coverage `backfilling` with a new `snapshot_sequence`; readers show importing and awaiting republication until the next manifest carries the subject |
| A producer whose ledger holds no due facts, or only `out_of_bounds` ones | Backfill finishes with `forwarded_through` set; history `complete` or `gap`, never unknown |
| A ledger fact dated two hours ahead of the forwarder's clock, nothing else changing | Forwarded on the first publisher run after it becomes due |
| A forwarding `507` during backfill, then resume | Coverage stays `backfilling` with a `storage_limit` gap (`history_reason` `storage_limit`), never `gap`; after resume the same `snapshot_sequence` and `forwarded_through`, the gap removed in the first accepted commit, no fact skipped |
| Projector-importer revoked with a `complete: false` `usage-summary` `last` and a complete `usage` `last` | Coverage readable, revision 1 absent: subject in scope as history unknown (`subject_unavailable`), state record written, group total labelled; the bound writer `own` |
| Projector (not the importer) revoked mid-publication after confirming a link | Legacy subject still selected; the writer `waiting`, not `own`; the new statistics Mac offers to confirm again with the same H |
| A conflicted `via` with an applied set naming one of the conflicting records, versus an empty applied set | With it: that decision applied; without: legacy facts before the earliest conflicting hour, writers held; identical on projector, Mac index and reconciler for the same applied set |

### 12.3 Fault injection

- Claim arrives before any manifest; manifest before its last day records.
- A `complete: false` publication interrupted, then resumed by the same Mac.
- Two full Macs take over the same parent concurrently, online and in two
  partitions.
- A reader receives an older input head after a newer one (A7).
- The taking-over Mac lacks one source's latest head, or is behind the last
  manifest it accepted itself (A4).
- The projector is revoked mid-publication; an old projector comes back
  online and does not resume (A10).
- The projector is revoked with a `complete: false` `last`; an existing member
  and a newly joined Mac both see it as unavailable; a takeover writes a
  sibling claim at its epoch; old and new readers converge on the same
  authority and result.
- A takes over, then B, then A again: the checkpoint at each epoch keeps the
  earlier term's inputs.
- A cold-start Mac while another owner's `usage-summary` head is
  `complete: false`: it waits and writes no epoch 1.
- The only claimant is revoked mid-publication: a Mac that accepted its
  result offers a `restart` with a checkpoint, and a new iPhone rejects a
  restart result behind that checkpoint; a Mac that accepted nothing still
  asks for confirmation before its `restart`.
- A successor claims while the projector is mid-publication, then the
  projector is revoked: the successor's claim is an orphan, it offers to
  claim again from the new tip, and cold devices wait meanwhile.
- A deposed Mac sees a successor claim and deletes its `manifest` at once;
  the successor then becomes unavailable: a new iPhone waits instead of
  accepting the deposed result. A deposed Mac revoked mid-way through
  deleting its old result keeps its claims readable (every clean-up commit
  is `complete: true`).
- A projector `507` after earlier commits of the run were acknowledged: the
  run is closed by a delete-only `complete: true` commit; readers keep the
  last accepted result, stale if the old manifest no longer matches; a
  revocation right after leaves its claims readable.
- The derived index is deleted and rebuilt while a subject is
  `check_failed`: the trusted set survives in `usage_legacy_trusted`, and the
  result is unchanged; with the sync database reset too, history unknown
  (`coverage_missing`) until a head verifies.
- A takeover whose first manifest is behind the predecessor's inputs: every
  existing reader rejects it (A7) and a new iPhone joining after the takeover
  rejects it too (A8 checkpoint check).
- The importer is revoked mid-backfill with a complete `last`: the forwarded
  part counts; days from `forwarded_through` on are `partial`
  (`importer_revoked`). With a `complete: false` `last`: history unknown on
  every reader.
- A forwarding commit gets a definite `507`: the commit is dropped, the
  importer's own `usage_hour` and day records still publish, coverage shows
  the `storage_limit` gap; when the coverage commit is refused too, the pause
  is reported locally and the importer's own usage keeps syncing.
- A projector commit gets a definite `507` mid-way through a multi-commit
  publication: readers keep the last complete result; nothing half-published
  is shown.
- A commit times out: it is resent byte-identical and never dropped.
- The process stops after the Relay accepted a forwarding commit and before
  the journal update: after restart no fact is counted twice or skipped.
- A device upgraded from 1.12 that stored staged rows without payload during a
  multi-commit publication decodes them.
- Partitioned takeovers write different handoff decisions for one producer:
  after convergence the subject is frozen in conflict, not silently changed.
- The derived index is deleted and rebuilt from the sync database.
- A new iPhone joins with no cached result; a Mac reinstalls.
- A claim record missing, duplicated with another body (rejected by head
  rules), or naming a parent the reader has not seen.
- Withdrawal of sharing during a backfill, and withdrawal while the
  projector is offline (readers show "awaiting republication").

Invariants asserted after each run:

1. No incomplete publication is ever shown.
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
12. For the same non-expiring inputs, a final day's record is the same on
    every later date, and its frozen expiring part was computed before any
    of its detail expired (or is the last part stored before then).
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
takeover. This run is a release gate (§ 11.7).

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
5. **Long-term size of forwarded history.** No automatic expiry in V1,
   bounded by the sharing switch, the user's clear action and the storage
   limit (§ 8.5); measured before release (§ 11.6).
6. **Storage of device views.** Both group and device views are published for
   the full history, full devices included; measured before release, with
   dropping full-device views as the fallback (§ 11.6).
7. **First projector.** The Mac on which the user turns the feature on,
   suggesting the importer when one exists; only one Mac shows the offer at a
   time once a claim exists.
8. **Custom scope as a group policy.** The group scope is everything; a Mac
   with exclusions shows its own custom total, labelled. A shared group
   policy can come later with a new `projection_version`.
9. **Successor writer start.** Out of V1 (§ 9.4). P2 uses the probe's replay
   floor and also checks that the replayed range is covered, because a floor
   alone does not prove the old events still exist.
10. **Readers of `via` usage_hour.** No client writes them (§ 1.4). Reader
    support and the H bound stay for compatibility; § 14 documents forwarding
    as `usage_legacy_hour` instead.
11. **Takeover without the predecessor's price table.** Allowed only after an
    explicit user confirmation, with a difference report split by cause:
    full devices' own snapshots, writer and legacy repricing, new or
    corrected facts, and deduplication and attribution (A4 (e)). Only the
    parts the projector prices are repriced. Shipping price tables with
    history is later work.
12. **Freshness threshold.** 1,200 seconds of the reader's connected time as
    a catching-up hint with the reset rule of § 7.4, matching the viewer's
    default quota stale bound (`docs/device-sync-collections.md` lines
    147–149); never a proof of completeness.

### 13.2 Still open

1. **Control records in their own collection.** If recovering claims,
   checkpoints, subject revisions and handoff decisions from an unavailable
   projector or importer proves too lossy in practice (A3's restart, § 9.2's
   re-confirmation, a `subject_unavailable` subject that waits for P2), move
   them into a small separate collection so a mid-publication revocation does
   not take them with the results. V1 keeps one collection, and closes every
   open run promptly (§ 6 step 14, A10) to keep that window short.
2. **Revoked inputs past the cap.** Whether to compress revoked devices'
   contributions so the lifetime cap of 96 contributing devices (§ 4.4) can be
   lifted, and in which phase.
3. **Link decisions on any full Mac.** V1 lets only the statistics Mac write
   handoff decisions (§ 4.7). Whether another full Mac should be able to
   request or record one, for a statistics Mac that runs unattended.
