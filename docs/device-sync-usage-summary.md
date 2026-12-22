# Unified device usage statistics and Linux history sharing

> **Status: design.** Nothing on this page ships yet. It specifies the first
> version (V1) across `vibebar-protocol`, the sync kernel
> (`Sources/VibeBarSyncKit`), the Mac (`Sources/VibeBarCore`), the iPhone app
> and the Linux probe, and names what the probe's real move to v2 (P2) and
> later phases add. File and line references are to `origin/main` at commit
> `bedd034e` unless another revision is named. Probe references are to the
> probe's `feat/v2-writer` branch at commit `91496c5`.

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

### 1.5 With device sync on, v1 usage leaves the group total on the importing Mac too

Found while checking 1.4. The usage the Mac publishes as `usage_cost_day`
comes from `local`, the merge of local and direct-remote (Cursor) snapshots
(`CostUsageService.swift:682–686`); the v1 probe snapshots
(`remoteSnapshots`) are not in it. Once a published total exists, the
displayed total is that published total (`CostUsageService.swift:705`), and
the device overview drops the v1 probes lane (`CostUsageService.swift:
213–215`). The v1 contribution survives only in the standalone aggregation
(`preSyncAggregations`, `CostUsageService.swift:698`). Not confirmed: which
visible surfaces still draw the standalone figure.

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
  correction is an upsert of the same key. A source reset raises the stored
  generation (`RemoteUsageLedger.swift:210–228`) and leaves older facts in
  place; `costSnapshots` does not filter on generation
  (`RemoteUsageLedger.swift:529–576`).
- v1 Grok "total only" records count as tokens: `tokenTotal` returns
  `totalOnly` first (`RemoteUsageLedger.swift:691–696`) and cost is zero when
  `totalOnly` is set (`:710`). The probe documents these as context-size
  snapshots that v1 historically counted (probe `docs/PROTOCOL-V2.md` lines
  140–141).
- A v1 Core that joins late adopts the first sequence it can decrypt
  (`RemoteUsageLedger.swift:186–205`); history before it is not in that
  ledger.
- v1 bucketing on the Mac uses the Mac's calendar: `RemoteCostSnapshotBuilder`
  is created without a calendar argument (`RemoteUsageLedger.swift:566`).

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
5. The handoff from a v1 probe to its v2 writer is a durable contract that
   every reader applies the same way, ready for P2.

### V1 non-goals

- No change to the roster wire format, the Relay, or the probe's upload path.
- No recomputation of a Mac's cost history from request detail.
- No automatic takeover or election.
- No archived day contributions after detail expires (the format reserves
  them).
- No session or transcript sharing from Linux, and no change to `request`.
- No double writing of derived results into old record kinds.

### P2 adds

- The probe's real switch to v2 at a future UTC hour H with a grace period,
  pairing-time approval that binds a writer to its v1 identity, and
  end-to-end completeness evidence from the probe's last v1 sequence to the
  forwarded history (a sealed coverage state).
- Grace-period reconciliation of v1 copies after H against v2 events.
- Revocation of the v1 identity after that evidence.

### Later

History sealing into archived day contributions before detail expires,
automatic takeover, price-table history distribution, session and
transcript sharing from Linux.

## 3. Terms

| Term | Meaning |
| --- | --- |
| publisher | The device that owns and signs the head over a record (the verified envelope owner). |
| origin | Where the usage was first recorded: a Mac's ledger, a writer's logs, or a v1 producer (`via`). |
| subject | The logical device a figure belongs to, the unit of a device view. A full Mac or a writer that never ran v1 is its own subject (its roster UUID). A machine that began as a v1 producer is a subject with a derived id (§ 4.5) that stays the same after it moves to v2. |
| projector | The one full Mac whose claim is the current authority (§ 5). It publishes the manifest and the day records. |
| importer | The full Mac whose v1 ledger holds a producer's facts and forwards them, named in the legacy subject's `importer` field (§ 4.6, § 8). |
| group view | The whole group's final result for a tool and day, `scope: "group"`. Read directly; never re-derived by adding device views. |
| device view | One subject viewed alone, before cross-device deduction (§ 6 step 11), `scope: "device"`. Two device views of one shared Cursor account each carry the account's full amount, so device views do not sum to the group view. |
| custom selection | Any other set of devices, or a Mac whose own preferences exclude a device or early history. Computed on that Mac from its index (§ 7.1); viewers do not offer it in V1. |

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
- `D(label, obj)` is unpadded base64url of `H(label, obj)` (V2 § 3), 43
  characters. Labels added by this design: `vibebar/v2/usage-summary-claim`,
  `/usage-summary-manifest`, `/usage-summary-day`, `/usage-summary-handoff`,
  `/usage-summary-scope`, `/usage-summary-pricing`, `/legacy-usage-id`,
  `/usage-subject`.
- Token and micro amounts are integers in `0…10_000_000_000_000`, the bound of
  `SyncCostAuthority.limit` (`SyncCostAuthorityRules.swift:11`). Model names
  pass `SyncUsage.validModel` (at most 256 bytes, `SyncUsage.swift:21–27`).
- A reader ignores unknown fields.
- A record of a new kind that fails validation is ignored on its own and
  never fails the head that carries it. This is a new requirement, not how
  the kernel behaves today: `SyncUsage.validatePayload` returns `nil` only
  for an unknown kind (`SyncUsage.swift:135`) and throws for a malformed
  record of a known kind (`syncRequire`, `:137–173`; `SyncRecords.swift:
  80–93`). The throw leaves the decode at `SyncStore.swift:520`, and the
  catch at `SyncStore.swift:563–567` marks the owner's whole stream
  `incomplete` and keeps the previous visible state, so one bad record
  blocks the entire head. The validators for `usage_legacy_hour`,
  `usage_legacy_coverage` and every `usage-summary` kind therefore catch
  every field error and return `nil` (stored without payload, skipped by
  readers) instead of throwing (§ 11.2). Otherwise one bad record from an
  importer or projector would stop that owner's whole `usage` or
  `usage-summary` stream on every new client. Existing kinds keep their
  current behaviour.

### 4.2 Collections and grants

| Kind | Collection | Written by | Read by |
| --- | --- | --- | --- |
| `usage_summary_authority` | `usage-summary` | the claiming full Mac | full, viewer |
| `usage_summary_manifest` | `usage-summary` | the projector | full, viewer |
| `usage_summary_day` | `usage-summary` | the projector | full, viewer |
| `usage_summary_subject` | `usage-summary` | the importer (legacy subjects) or the projector (writer subjects) | full, viewer |
| `usage_summary_handoff` | `usage-summary` | the projector | full, viewer |
| `usage_legacy_hour` | `usage` | the importer | full |
| `usage_legacy_coverage` | `usage` | the importer | full |

`usage-summary` is a new collection: full devices `rw`, viewers `r`, writers
nothing. It is added like `quota-forecast` was: listed at generation 1 in a
new roster version with packets for every full device, every viewer and
recovery (V2 § 4, § 4.1). The roster wire does not change. Viewers do not
read `usage_legacy_hour` or `usage_legacy_coverage`; they filter `usage` by
kind (`SyncStore.visiblePage`, `SyncStore.swift:673–700`).

Every `usage-summary` payload is at most 32 KiB, the existing viewer bound
for day records (`SyncCollection.usageDayPayloadLimit`,
`SyncCollection.swift:16–21`), so a viewer pages the collection with that
bound and never opens anything larger. `usage_legacy_hour` parts follow the
`usage_hour` part budget of 600 KiB (`SyncUsagePublisher.partBudget`,
`SyncUsagePublisher.swift:13`). All records stay within the protocol's
1 MiB record and 4 MiB commit limits (V2 § 6).

### 4.3 `usage_summary_authority`

Identifier `authority/<epoch>/<publisher>`. A claim is never overwritten or
deleted. Because the epoch and publisher are in the identifier, a publisher
makes at most one claim per epoch.

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `epoch` | integer, 1 … 2^53 − 1 | 1 for a group's first claim; otherwise exactly the parent's epoch + 1 |
| `publisher` | lower-case UUID | Must equal the record owner |
| `previous_claim` | 43-char digest or `null` | `null` exactly when `epoch` is 1; otherwise `D("vibebar/v2/usage-summary-claim", parent)` |
| `predecessor_manifest` | 43-char digest or `null` | `D("vibebar/v2/usage-summary-manifest", m)` of the last manifest the claimant accepted from the parent's publisher; `null` if it accepted none |
| `roster_version` | integer ≥ 1 | A roster version the claimant verified in which it is `full` and `active` |
| `reason` | `"initial"` or `"takeover"` | `"initial"` only with epoch 1 |
| `created_at` | integer | The claimant's clock; display only, never compared |

Validation: owner equals `publisher`; the publisher's entry is `full` in the
reader's roster and `active` in `roster_version`; `roster_version` is not
above the reader's newest verified version; the parent rule above holds.
A claim from a device revoked since then stays valid (§ 5, A6).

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

Identifier `manifest`, one per publisher, replaced by each publication.

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `authority_claim` | 43-char digest | Digest of the publisher's own claim this result belongs to |
| `projection_version` | integer ≥ 1 | Algorithm version. Raised for any change that alters numbers for the same inputs (dedup, account rules, normalisation, bucketing). Starts at 1 |
| `pricing_revision` | string, 1–128 bytes of `[A-Za-z0-9_-]` | `PricingResolver.activeRevision` used for every price the projector computed; same character rule as `SyncUsage.estimateCost` (`SyncUsage.swift:34–40`) |
| `pricing_digest` | 43-char digest | `D("vibebar/v2/usage-summary-pricing", …)` of the canonical price table used |
| `inputs` | array, at most 96 | One entry per device whose `usage` records were read, sorted by `owner` |
| `inputs[].owner` | UUID | Device id |
| `inputs[].head` | integer ≥ 1 | The verified visible `usage` head number used |
| `inputs[].head_hash` | 43-char digest | `H` of that head (V2 § 6) |
| `inputs[].observed_through` | integer or `null` | The watermark, in Unix seconds, up to which the source itself confirmed it had scanned or imported, as round 2 agreed; distinct from the source's newest event time, and never derived from event times. No V1 record states such a watermark for a full device or a writer, so V1 writes `null` (unknown) for every input; a later source-published watermark fills it without a schema change. Freshness is judged from heads and roster state (§ 7.3), not from this field |
| `handoff_digest` | 43-char digest | `D("vibebar/v2/usage-summary-handoff", {"handoffs": [...]})` over the handoff records applied, sorted by id; an empty list when none |
| `time_zones` | object, at most 96 entries | Subject id → IANA time-zone identifier used to bucket that subject's writer or legacy facts, copied from its subject record |
| `scope_digest` | 43-char digest | `D("vibebar/v2/usage-summary-scope", {"subjects": [[subject, revision], ...]})`, the group scope sorted by subject; full devices carry revision 0 |
| `summary_digest` | 43-char digest | SHA-256, unpadded base64url, of the concatenation in ascending id order of `fields(id, H("vibebar/v2/usage-summary-day", payload))` for every `usage_summary_day` record in this result |
| `day_count` | integer ≥ 0 | Number of those day records |
| `generated_at` | integer | The projector's clock; display only |

Size. An input entry is about 150 bytes of canonical JSON and a
`time_zones` entry about 115 (a 45-character subject id and a zone of up to
64 bytes). At 96 of each the manifest is about 14.4 + 11.0 + 1 ≈ 26.4 KB,
under the 32 KiB bound; at 128 of each it would be about 34.9 KB, over it.
The projector never publishes a manifest whose canonical encoding exceeds
32 KiB or whose `inputs` or `time_zones` would exceed 96 entries: it keeps
the previous result, stops publishing and reports "Group too large for
shared statistics" on that Mac. Readers then see the result go stale
(§ 7.3). A protocol vector covers a manifest at exactly 96 + 96 entries with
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
  "generated_at": 1797994900
}
```

The legacy subject's history arrives through Mac A's `usage` records, so it
needs no input entry of its own; Mac A's head covers it.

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
| `ledger_tokens` | amount or `null` | Tokens on the request-ledger axis (`usage_token_day`). Decided per tool and day: `null` only when a full device in this record's scope that has a `usage_cost_day` row for this tool and day lacks token coverage (§ 6 step 11); readers then show `tokens`, as the Mac does today (`CostUsageService.swift:88–90`) |
| `unpriced_tokens` | amount, ≤ `tokens` | Tokens counted with no price in the projector's table. Shown, never treated as free |
| `models` | array of at most 20 `[name, tokens, micros]` | Sorted by micros, then tokens, descending; each row bounded by the day's totals, as in `usage_cost_day` |
| `models_truncated` | boolean | True when more models existed or a full device's own rows were already truncated; the remainder is unattributed |
| `sources` | array of distinct strings | Which contributions are in the figure: `full_snapshot`, `writer_hour`, `legacy_hour`. `archived_day` is reserved for a day with a contribution but no per-request detail; V1 never writes it and a V1 reader treats it like the others |
| `partial` | boolean | True when a subject in this record's scope has an unknown contribution on this day: a known gap covering the day, or history not yet forwarded (§ 8.5) |

Group totals are read from group records. A reader never adds device records
to get a group figure. A day with no usage in a scope and no unknown
contribution has no record. A day on which a subject's contribution is
unknown always has a record in that subject's device scope and in the group
scope, with zero amounts if nothing is known yet and `partial: true`, so an
unknown day is never shown as a zero or as an absent day (§ 8.5 says which
days).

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
Immutable; a change is a new revision.

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `subject` | subject id | For a legacy subject, `s-` + `D`-style base64url of SHA-256 over `"vibebar/v2/usage-subject"`, NUL, `fields(v1 workspace, v1 producer)`. For a writer subject, the writer's roster UUID |
| `revision` | integer ≥ 1 | 1, then exactly the parent's + 1 |
| `previous` | 43-char digest or `null` | `null` exactly for revision 1; otherwise `H` (base64url) of the parent payload |
| `origin` | `"legacy"` or `"writer"` | How the subject entered the group |
| `legacy` | `{"workspace", "producer"}` or `null` | The v1 identity (two UUIDs); required for `legacy`, `null` for `writer` |
| `importer` | lower-case UUID or `null` | The full Mac whose forwarded facts count for this subject (§ 6 step 2). Required for `legacy`, `null` for `writer`. Revision 1 sets it to the record owner. Every later revision copies it from its parent unless that revision is the explicit user action that changes the importer (§ 8.1) |
| `writer` | UUID or `null` | For `writer`: the writer's roster UUID, required. For `legacy`: always `null` in V1. The v1 → v2 binding lives only in handoff records (§ 4.7, § 9), never here, so a concurrent subject revision cannot add, drop or contradict it |
| `name` | string, 1–256 bytes, no control characters | Label other devices show. The bound and character rule are the `device` record's name rule (`SyncUsage.swift:179–183`) |
| `time_zone` | IANA identifier, 1–64 bytes, accepted by `TimeZone(identifier:)` | Fixed accounting time zone. Revision 1 sets it; a later revision with a different value is invalid in V1 |
| `sharing` | boolean | `true`: the owner consents to sharing this subject's history with the group. `false`: withdrawn (§ 8.6) |
| `created_at` | integer | Display only |

Ownership: revision 1 of a legacy subject is written by its importer; of a
writer subject by the projector, after the check in § 6 step 3. A later
revision may be written by any full device, but only on an explicit user
action on that Mac (rename, withdraw or restore sharing, or make this Mac
the importer). Writing a revision does not change `importer` unless the
action is "make this Mac the importer"; a rename or withdrawal from another
Mac copies `importer` from the parent. No revision is written automatically,
by the projector or anyone else, after revision 1. Concurrent revisions with
the same parent resolve like claims: the lower owner UUID wins and the
conflict is shown.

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

The durable v1 → v2 contract (§ 9) and the only source of the binding
between a legacy subject and its writer. Identifier
`handoff/<via>/<sequence>`, written only by the projector, never overwritten
or deleted. For one `via` and `sequence`, among the valid records (owner is
the publisher of a claim on the selected chain, named in `authority_claim`),
the one under the lowest epoch wins; any other is reported as a handoff
conflict and ignored.

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `authority_claim` | 43-char digest | Digest of the claim (§ 4.3) the projector held when it wrote this record. The record is valid only when that claim is on the reader's selected chain (A2) and the record owner is that claim's publisher |
| `via` | UUID | The v1 producer id, as the writer's marker names it |
| `subject` | subject id | The legacy subject whose `legacy.producer` is `via` |
| `writer` | UUID | The writer whose `device` record carried the marker |
| `hour` | UTC hour | The marker's hour. For `sequence` 1 this is H: v1 facts count for `t < H`, the writer for `t ≥ H`. For a successor it is the hour the replacement identity named, H or later (§ 9.4) |
| `start` | UTC hour | The first hour this record's writer counts. For `sequence` 1 it equals `hour`. For a successor it is fixed once, when the record is written, by § 9.4's rule; readers use it as written and never re-derive it |
| `sequence` | integer ≥ 1 | 1 for the contract; 2, 3 … only for a successor writer (§ 9.4) |
| `previous_writer` | UUID or `null` | `null` exactly when `sequence` is 1 |
| `marker_head` | integer ≥ 1 | The writer's `device` head number at which the marker was observed |
| `marker_hash` | 43-char digest | `H` of that head |
| `recorded_at` | integer | Display only |

```json
{
  "schema": 1,
  "kind": "usage_summary_handoff",
  "id": "handoff/1e000000-0000-4000-8000-000000000002/1",
  "authority_claim": "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC",
  "via": "1e000000-0000-4000-8000-000000000002",
  "subject": "s-SSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSSS",
  "writer": "0c000000-0000-4000-8000-00000000000c",
  "hour": "2026-12-23T14:00:00Z",
  "start": "2026-12-23T14:00:00Z",
  "sequence": 1,
  "previous_writer": null,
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
| `facts[].ex` | `null` or `"context_size"` | Set for a Grok `total` fact: forwarded for audit, excluded from statistics (§ 8.4) |

These are forwarding bounds chosen here, not v1 bounds (§ 1.6), and real v1
data can exceed them: a long multibyte model name, a count above 10^9, or an
unusual `accounting` value. A fact outside them is not forwarded; the
coverage record counts it under `excluded.out_of_bounds` and its hour
becomes a gap. Every ledger fact is therefore either forwarded or counted in
`out_of_bounds`: forwarded facts + `excluded.out_of_bounds` = ledger facts,
per tool and hour (§ 12.3 invariant 7).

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
the same commit as the facts it describes. Identifier `v1cov/<via>`.

| Field | Type and bounds | Meaning |
| --- | --- | --- |
| `subject`, `via` | as above | |
| `state` | `"backfilling"`, `"catching_up"`, `"complete"`, `"gap"`, `"withdrawn"` | § 8.5 |
| `first_sequence` | integer ≥ 1 or `null` | Lowest v1 batch sequence in the importer's ledger (`remote_imported_batches`); above 1 means earlier history is not held |
| `snapshot_sequence` | integer or `null` | The ledger's `last_sequence` when the first backfill began |
| `imported_through` | integer or `null` | The `last_sequence` whose facts are all forwarded |
| `forwarded_through` | UTC hour or `null` | During `backfilling`: every ledger fact with `t` before this hour is forwarded or counted as excluded; facts at or after it may not be forwarded yet. Backfill runs in hour order, so this advances with each commit. `null` before the first commit. Once `catching_up` or later it is the hour after the newest forwarded `t` |
| `first_t`, `last_t` | integers or `null` | Earliest and latest forwarded `t` |
| `fact_count` | integer ≥ 0 | Forwarded facts, `ex: "context_size"` facts included and `out_of_bounds` facts not (they are never forwarded). So `fact_count + excluded.out_of_bounds` = the ledger's facts for this producer, before any handoff deletion; `excluded.after_handoff` counts forwarded facts later deleted by a contract, so the identity becomes `fact_count + out_of_bounds + after_handoff` = ledger facts once one exists |
| `facts_digest` | 43-char digest | SHA-256 over `fields(lid, H("vibebar/v2/legacy-usage-id", fact))` for every currently forwarded fact (exactly the `fact_count` facts) in `lid` order |
| `excluded` | `{"context_size": n, "out_of_bounds": n, "after_handoff": n}` | Counts of ledger facts not counted, by reason |
| `gaps` | array of at most 16 `{"from", "to", "reason"}` | Known missing ranges. `from` and `to` are Unix seconds, `from` inclusive and `to` exclusive; `from` is `null` only for `before_first_sequence` (start unknown), `to` is `null` only for an open-ended gap (`storage_limit`, `v1_stuck` while ongoing). Reasons `before_first_sequence`, `out_of_bounds` (the hour of each excluded fact; adjacent hours merge, and past 16 entries the last entry widens to cover the rest), `v1_stuck`, `storage_limit` (§ 8.3) |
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
  "first_t": 1766000000,
  "last_t": 1797994815,
  "fact_count": 48211,
  "facts_digest": "LLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLLL",
  "excluded": {"context_size": 311, "out_of_bounds": 0, "after_handoff": 0},
  "gaps": [],
  "updated_at": 1797994900
}
```

## 5. Authority

A full device has broad trust; it can sign rosters. These rules stop
program faults, stale state, concurrent actions and leftovers of revoked
devices from producing wrong or flapping numbers. They do not defend against
a malicious full device.

**A1. Claim validity.** A claim counts only if § 4.3's validation holds.
*Prevents:* a stray or forged record from a writer or viewer, or an
`Int64.max` epoch, from taking or freezing authority.

**A2. Chain selection.** A reader collects every valid claim from every
owner, revoked owners included. Epoch-1 claims are roots. Among roots, and
among children of one parent, the claim with the lowest publisher UUID is
selected. The reader walks from the selected root through selected children;
the last claim on that path is the current authority. A claim whose parent
is not on the selected path is an orphan: ignored and reported as a conflict.
*Prevents:* readers disagreeing about the projector given the same records.

**A3. Creation.** When no valid claim exists, a full Mac writes epoch 1 when
the user turns unified statistics on there. If a v1 probe is selected for
totals on some Mac, the app suggests that importer as the first projector.
*Prevents:* two Macs silently publishing competing first results.

**A4. Takeover.** Only an explicit user action on a full Mac writes a
successor claim. Before writing it the Mac (a) is `active` and `full`, (b)
has drained the feed, (c) holds the current authority's last accepted
manifest, or knows there is none, and names it in `predecessor_manifest`,
(d) has verified, for every input of that manifest, a `usage` head at least
as high (equal head numbers with equal hashes), and (e) holds the same
`pricing_digest`, or the user confirmed that the result will be repriced with
this Mac's table. Until (d) holds the button reads "Catching up". The new
claim is the selected chain's tip + 1, naming the tip.
*Prevents:* a new projector replacing today's figures with last week's, and
silent repricing on a change of Mac.

**A5. Concurrent claims.** Two claims on one parent resolve by A2. The losing
Mac sees it lost, stops publishing manifests and day records, and shows the
conflict. It keeps its claim record. If a late branch changes the selection,
the new authority's result is still subject to A7, so a reader never replaces
its result with one built on older inputs. Two offline partitions can both
take over; the result converges once both are online. This is eventual
convergence, not global mutual exclusion.
*Prevents:* flapping between two results and regression to older data.

**A6. Revocation.** A claim's validity is judged at the roster version it
names, so revoking its publisher does not void it or revive an earlier epoch.
A revoked current authority can no longer publish (the Relay rejects its
commits, V2 § 11); readers show its last accepted result as stopped and offer
takeover on any full Mac. A revoked owner is verified at exactly its roster
`last` (V2 § 4), and the Relay holds only an owner's newest state (V2 § 6).
Two cases follow:

- The revoked projector's `last` `usage-summary` head is `complete`: its
  records stay readable (`SyncViewer.usageDays` and the Mac index already
  read revoked owners), so its last complete result is available to every
  device, including one that joins after the revocation.
- Its `last` head is `complete: false` (revoked mid-publication): a reader
  that already showed an earlier complete state keeps it (the visible state
  is replaced only by a complete head, `SyncStore.swift:547`). A device that
  joins after the revocation has no earlier visible state, and the Relay no
  longer holds the earlier complete version, so it gets no result from that
  authority. It shows "Waiting for shared statistics" (A9), never zero,
  until a takeover publishes.

*Prevents:* a removed Mac's high epoch either blocking the group forever or,
if filtered out, letting an older epoch's stale result return.

**A7. Input watermark.** A reader accepts a manifest only if, for every input
of the last manifest it accepted (from any authority), the new manifest has
the same owner with a head at least as high, and with an equal head the same
`head_hash`. One exception: an owner may be absent from the new manifest when
the reader's roster lists it as revoked and the reader itself cannot read
that owner's `usage` at its roster `last` (purged, or never delivered to this
reader); the reader shows the dropped owner as a diagnostic. Otherwise it
keeps the accepted result, marks it stale and shows "Waiting for the
statistics Mac to catch up". Input growth is bounded by § 4.4: past 96
inputs the projector does not publish and reports "Group too large".
*Prevents:* a takeover, a late branch or a restored old Mac moving figures
backwards, and two different states sharing one head number, without
freezing the group forever on an owner that legitimately left.

**A8. Manifest acceptance.** Besides A7, a manifest is accepted only when its
owner is the current authority, `authority_claim` is that claim's digest, the
owner's `usage-summary` head is `complete`, `day_count` and `summary_digest`
match the owner's visible day records, and `projection_version` is one the
reader supports. A newer `projection_version` keeps the accepted result and
asks the user to update. Macs also recompute `handoff_digest`,
`scope_digest` and `time_zones` from the records they hold and report a
mismatch as a diagnostic; it does not block display. A manifest under a
`takeover` claim must also dominate, by A7's rule, the predecessor's
manifest when it is readable: the newest readable `manifest` of the parent
claim's publisher whose `authority_claim` is the parent claim (normally the
one `predecessor_manifest` names; A10 keeps it). If none is readable the
check is skipped and reported. This lets a reader with no accepted result
(A9) enforce the rule that a new publisher's statistics take effect only when
its inputs are not behind the previous manifest's, which A7 alone enforces
only for readers that accepted that manifest.
*Prevents:* half-published results, leftover day records from an earlier
publication, and results of an algorithm the reader does not know.

**A9. Cold start.** A device with no accepted manifest accepts the first one
that passes A8; A7 has nothing to compare. If only a revoked authority's
result exists, it is shown as stopped. If none exists, the device shows
"Waiting for shared statistics" and never zero.
*Prevents:* a newly paired iPhone or a reinstalled Mac reporting an empty
history as a real zero.

**A10. Deposed publisher cleanup.** A Mac that is no longer the authority
keeps its claims. Once a successor's manifest passes A8 on that Mac, it
deletes its own day records with ordinary tombstones and keeps its
`manifest` record, which A8 needs for a cold reader's predecessor check. The
kept manifest never counts as current: A8 accepts only the current
authority's manifest. It never resets `usage-summary`, because a reset deletes everything below the base,
claims included (V2 § 6).
*Prevents:* storage growth from old results, and loss of the claim history
and of the predecessor manifest.

**A11. Old clients.** Only a client that implements this page can claim or
take over. A 1.12.x Mac that revokes the projector leaves the authority
vacant; new clients show that and offer takeover (A6).

## 6. Projection

The projector runs off the main actor, outside SwiftUI updates, and stops
while Cost Privacy Mode or demo mode is on (as the sync runtime does, see
`AGENTS.md`, "Device sync v2 Core"). It runs when an input head, a
`usage-summary` configuration record or the price table changes, at most once
per 600 seconds (the device interval, V2 § 9) except for the first
publication and a takeover.

1. **Snapshot inputs.** In one read of the sync database take, for every
   owner, the verified visible `usage` head and hash, the roster, and the
   visible `usage-summary` claims, subject and handoff records. The index
   already advances only by verified heads (`SyncUsageIndex.swift:365–460`);
   extend it with a `usage_legacy_facts` table fed from `usage_legacy_hour`
   and a `usage_legacy_coverage` table, cleared and rebuilt per owner and
   record key exactly as the other kinds are (`SyncUsageIndex.swift:
   372–403`). Raise `usageIndexFormat` (`SyncUsageIndex.swift:79`) so every
   owner is read again.
2. **Validate.** Records that fail § 4 are ignored. Legacy facts count only
   from the device in the `importer` field of the subject's selected
   revision; for a `lid` that importer lacks, the copy from the `importer`
   of the newest earlier revision that names a different importer and has
   it counts. Legacy facts of a subject whose selected revision has
   `sharing: false`, or with no subject record, are ignored. Withdrawal
   drops only the legacy facts: a writer bound to that subject by a contract
   keeps counting its events from `start`, under the writer's own subject
   (step 11).
3. **Handoff bounds.** Derive the contracts (§ 9.2). A legacy fact of `via`
   counts only when `t < H`; a writer event counts only when `t ≥` its
   record's `start` (and before a successor's `start`, § 9.4). Events of a
   writer held by an unresolved marker (§ 9.3) do not count. A writer's
   `usage` counts only once the projector has verified a `device` head for
   that writer: `device` and `usage` are separate heads, and the marker's
   ordering before v2 usage holds within the writer's feed, not across
   collections at a reader. If the verified `device` record carries
   `replaces`, the writer's events are held until the contract is written
   (or the marker is resolved as a conflict, § 9.3). No writer-subject
   record (§ 4.6) is created before this check. Excluded counts go to the
   difference report.
4. **Exclude non-usage.** Legacy facts with `ex` set do not count. Failed
   requests follow the existing rule: they carry no tokens or cost
   (`COALESCE(status,'')!='failed'`, `SyncCostAuthority.swift:89`).
   `usage_legacy` pre-sync day totals stay out of the group result, as they
   already are once a device has cost coverage (`docs/device-sync-
   collections.md` lines 395–398).
5. **Portable-id winners.** Reuse `chooseWinners`
   (`SyncUsageIndex.swift:487–502`): full's own, then source's own, then
   `via`; highest parser; lowest device; record id and position. Legacy facts
   have no portable id; they never win or lose against events, and a copied
   log without ids counts twice, as V2 § 12 already states for `id: null`.
6. **Coverage-aware deduction.**
   - Full devices: the existing views `usage_cost_adjusted`
     (`SyncCostAuthority.swift:77–111`) and `usage_token_adjusted`
     (`SyncTokenAuthority.swift:23–45`), unchanged: a losing full copy is
     subtracted from its own day only when the winner's device has coverage
     and a day row for that tool and source day.
   - Writers: a writer event is not counted in `micros` or `tokens` when
     its native id's winner is a full event whose device has
     `usage_cost_coverage` and a `usage_cost_days` row for that tool and
     `source_day` (the same `EXISTS` test, `SyncCostAuthority.swift:90–96`):
     both fields are on the cost-snapshot axis, and that full device's
     `usage_cost_day.tokens` already holds the request. Separately, the
     event is not counted in `ledger_tokens` when the winner's device has
     token coverage and a token day (the test at
     `SyncTokenAuthority.swift:32–37`). Otherwise the best writer copy counts
     on that axis. The cost-snapshot axis (`micros`, `tokens`) and the
     ledger axis (`ledger_tokens`) are decided separately, each by its own
     coverage test.
   - Full-device day rows come from `usage_cost_day` and `usage_token_day`
     as published; the Mac's cost history is never recomputed from detail.
7. **Account rules.** Group view: `SyncCostAuthority.table(included,
   combineAccounts: true)` (`SyncCostAuthority.swift:130–226`), which picks
   Cursor account rows, the anonymous-copy rule and the `gx-*` dashboard
   remainder. Device view of a full device: the same account rules for that
   one device with `combineAccounts: false`, its Cursor rows combined by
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
   `tokenTotal` (`RemoteUsageLedger.swift:691–696`), with `ex` facts already
   removed in step 4.
9. **Unpriced tokens.** A priced-by-projector fact with no price adds its
   tokens to `tokens`, `ledger_tokens` and `unpriced_tokens`, and 0 to
   `micros`. A non-Grok `total` fact is always unpriced.
10. **Day bucketing.** Full-device rows keep their labels. A writer event or
    legacy fact: test H on the UTC timestamp first (step 3), then convert the
    timestamp to the subject's `time_zone` and take `YYYY-MM-DD`. The day of
    H can hold both v1 and v2 usage; ownership is decided by the timestamp,
    never by the day label.
11. **Output.** Per tool and day: the group record is the combined full table
    plus every writer and legacy contribution counted after steps 3–6 in the
    group scope. Group `ledger_tokens` is the sum of the full devices'
    ledger-axis day rows (the `SyncTokenAuthority.table` source over the
    adjusted views) plus the writer tokens counted on the ledger axis (step
    6) plus legacy tokens. It is `null` for that tool and day only when a
    full device in the group scope that has a `usage_cost_day` row for that
    tool and day lacks token coverage. The shared code computes it this way
    instead of calling `SyncTokenAuthority.days(included)` unchanged:
    `days` returns `nil` for every day as soon as any included device lacks
    token coverage (`SyncTokenAuthority.swift:67–68`), and the group scope
    includes revoked pre-coverage Macs and newly paired Macs forever, which
    would null the ledger axis for the whole group permanently.

    Device records show one subject viewed alone, before cross-device
    deduction: a full device's record comes from its unadjusted
    `usage_cost_days` / `usage_token_days` (step 7), with `ledger_tokens`
    `null` when that device lacks token coverage; a writer subject's record
    holds every event inside its handoff bounds, the best copy per portable
    id within that subject, whether or not another device won it; a legacy
    subject's record holds its counted legacy facts plus, when a contract
    exists, its bound writer's events from `start`, so its device view
    joins both halves. For writer and legacy records `ledger_tokens` equals
    `tokens`. A device view therefore shows what that device logged, and
    device views do not sum to the group view (§ 3).

    Models merge by name; the top 20 by micros then tokens are kept and
    `models_truncated` is set when any were dropped or a full row set was
    already capped at 20.

    The group scope is every subject: every full device and every unbound
    writer the roster lists, revoked ones included, and every legacy subject
    whose selected revision has `sharing: true`, with full history. Writers
    bound by a contract are not separate subjects in the group scope,
    `scope_digest` or `time_zones`; their counted events enter once, through
    the legacy subject. When the legacy subject's selected revision has
    `sharing: false`, its legacy facts leave the result, and the bound
    writer's events from `start` count under the writer's own subject (its
    roster UUID, revision 0 in `scope_digest`, bucketed in the legacy
    subject's `time_zone` and listed under its UUID in `time_zones`): they
    are v2 usage, not the history the user withdrew. Local preferences
    (`excludedCostDevices`, `excludedLegacyDevices`,
    `DeviceSyncPreferences.swift:7–8`) do not change the group scope.

    Partial days (§ 8.5): for each legacy subject whose coverage marks days
    unknown, the projector writes a device record and a group record for
    each such day, with zero amounts when nothing else is known and
    `partial: true`.
12. **Publish.** Compare each record with what the projector last published
    and send only changes and deletions, with the manifest last. If the
    changes fit one commit (the publisher's 2 MiB batch budget,
    `SyncUsagePublisher.swift:14`) they go in one `complete: true` commit.
    Otherwise every commit but the last is `complete: false`; readers keep
    the previous state on screen until the final complete head (V2 § 6,
    `SyncStore.swift:545–547`). The manifest's `summary_digest` covers the
    exact day set, so a reader detects any leftover or missing record.

The reference reconciler (§ 12.1) implements steps 2–11 independently.

## 7. Readers

### 7.1 Mac

Reads: claims, the authority's manifest and day records, subject records
(names, time zones) and handoff records, through the kernel's
`SyncUsageSummary` reader (§ 11.2). Request lists, the activity slots and
the quota-forecast activity keep reading request detail from
`usage_remote_events`; legacy facts are not listed as requests in V1.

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
   from group records, device cards from device records.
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

### 7.2 iPhone

Reads: the same records through `SyncViewer.usageSummary()`, paged by kind
within 32 KiB (§ 4.2). It keeps no request index and no price table.

- Before adoption it uses `SyncViewer.usageDays()` as today. The first
  accepted manifest switches it; adoption and the last accepted result live
  in the kernel store, so a relaunch shows them before the network answers.
- The total, trend, heatmap, tool and model lists come from group records.
  The device list comes from device records and is labelled per device, not
  as shares of the total; fractions may add to more than 100 %
  (`UsageReport.swift:177–188` currently sums `byDevice` into shares and
  must change). A legacy subject's name comes from its subject record.
- Widgets keep reading the snapshot; a subject name in a widget is marked
  privacy-sensitive like other device and project names.

### 7.3 States shown

| State | Mac | iPhone |
| --- | --- | --- |
| No claim yet | Today's figures; on a full Mac an offer to turn unified statistics on | Today's figures |
| Claim, no accepted manifest | Today's figures, "Preparing shared statistics" | Today's figures, same note |
| Before adoption, a v1 machine bound to a writer | Today's figures, which hold that machine's usage only before H: the v1 copy is cut at H (§ 9.5) and the writer is not yet counted (§ 1.1). The machine shows "Moved to v2: usage from <H> appears with shared statistics" | Today's figures (no Linux history before adoption) |
| Accepted, current | Unified figures, "Updated <time>" from `generated_at` | Same |
| Stale | Last accepted figures, "Not updated since <time>" and why: statistics Mac offline, revoked, catching up, or newer format | Same text; takeover only on a Mac |
| Backfill | Unified figures; the legacy subject shows "Importing history" while its coverage is `backfilling` or `catching_up`; days not yet forwarded are marked partial | Days not yet forwarded are marked partial; the subject's import state is shown on a Mac |
| Gap | `partial` days marked; the subject shows "History incomplete" with the gap ranges | Days marked partial; the gap ranges are shown on a Mac |
| Group too large | "Group too large for shared statistics" on the projector; last accepted figures marked stale (§ 4.4) | Stale, as above |
| Authority conflict | Banner with the competing Macs and a Resolve action (a takeover from the chosen Mac) | "Statistics conflict: resolve on a Mac" |
| Handoff conflict | The subject shows "Move conflict" and the writers involved | Subject marked |

A result is stale when the authority is revoked or not `current` (V2 § 9),
or when for any input owner the reader has verified a newer `usage` head
than the manifest names for 1,200 seconds of its own connected time (twice
the device interval).

## 8. History forwarding

### 8.1 Who forwards

The importer: the full Mac whose `RemoteUsageLedger` holds the producer and
on which the user enabled history sharing for it. Enabling writes the
subject's revision 1 (§ 4.6) with this Mac's current time zone and the v1
machine's alias as `name`, which the user can edit before confirming, and
`importer` set to this Mac. If another Mac holds a later v1 ledger for the
same producer (after a v1 Core rotation), the user can make it the importer
by an explicit action on that Mac: it writes the next subject revision with
`importer` set to itself. Only that action changes `importer` (§ 4.6).
Facts from both importers dedupe by `lid` (§ 6 step 2). A Mac forwards a
producer's history only while it is the `importer` of the selected revision
or of an earlier one: the previous importer keeps its forwarded records (they
fill `lid`s the new importer lacks, § 6 step 2) but stops adding to them, and
keeps applying deletions (§ 8.3) until the user clears the subject there. A
revoked importer's records stay as its roster `last` left them.

Forwarding runs inside `SyncUsagePublisher.publish`, after the hour parts and
before the aggregate records, sharing its batch and its `complete` flag. It
must: the importer's `usage` collection has one head stream, and the
publisher hides an upgrade or backfill behind `complete: false` commits
(`SyncUsagePublisher.swift:297–317, 336–354`). A separate component
committing `complete: true` in between would expose a half-built state.

### 8.2 Legacy id

`lid` is unpadded base64url of SHA-256 over `"vibebar/v2/legacy-usage-id"`,
NUL, `fields(v1 workspace, v1 producer, event_key)`, with the two UUIDs in
lower case. The label differs from the portable id's
`vibebar/v2/usage-id` (`SyncUsage.swift:75–83`), and a legacy id is never
written into `events[].id`: it cannot match an id a parser derives from a
log's native request id, and putting it there would break V2 § 12's
identity rule.

### 8.3 Increments, corrections and deletions

The forwarder keeps a local journal in the sync database:
`(lid, hour, part, digest)` for every fact it published.

- A new or upserted fact is written into the part for its hour. An upsert
  that changes `occurred_at` across an hour removes the fact from the old
  hour and adds it to the new one in the same commit.
- The v1 ledger never deletes a fact (§ 1.6), so forwarding deletes a fact
  only when it moves hour, when a handoff bound excludes it (§ 9.5), on
  withdrawal (§ 8.6) or when the user clears the subject.
- Facts of every source generation are forwarded and counted, matching what
  the Mac counts today (§ 1.6). See question 4 in § 13.
- The first backfill takes `snapshot_sequence` from the ledger, then
  forwards the facts in hour order in bounded batches as `complete: false`
  commits, advancing `forwarded_through` with each, then later imports, then
  marks `complete`.
- Storage limit. Forwarded history shares the importer's single `usage` head
  stream with its own `usage_hour` and day records (§ 8.1). When the Relay
  answers a commit with its storage-limit error (V2 § 8), or the importer's
  own estimate says the next commit would exceed the hosted limit, the
  publisher retries the batch without the forwarding parts, so the
  importer's own `usage_hour` and day records keep syncing. Forwarding pauses
  and the coverage record (small, always written) moves to `gap` with an
  open-ended `storage_limit` gap from `forwarded_through`. It resumes only
  on a user action after space is available.

### 8.4 Grok total-only facts

A v1 Grok fact with `total_only` set is a context-size snapshot, not usage.
It is forwarded with `ex: "context_size"` so the history stays auditable,
and it is excluded from tokens, cost and request counts. Grok facts are
therefore forwarded like any other; per tool and hour, forwarded facts +
`excluded.out_of_bounds` = ledger facts (§ 4.8), and `fact_count` and
`facts_digest` are defined against that (§ 4.9). Other tools' `total_only` facts count as tokens,
unpriced.

The importer shows a difference report per subject when sharing is enabled
and whenever it changes:

```text
v1 ledger tokens (as counted today)        T_v1
− Grok context snapshots                   T_context
− facts at or after the handoff hour       T_after
− facts outside the forwarding bounds      T_bounds
= tokens in the shared statistics          T_shared
```

The importing Mac's own Linux figure can fall by `T_context` when it adopts
the unified result; that is a correction, not a loss.

### 8.5 Coverage states

| State | Meaning |
| --- | --- |
| no record | Sharing not enabled |
| `backfilling` | First pass running; facts so far are visible but incomplete |
| `catching_up` | First pass done; imports after `snapshot_sequence` being forwarded |
| `complete` | Every fact in the ledger through `imported_through` is forwarded (`facts_digest` equals the digest computed from the ledger) |
| `gap` | Complete as far as the ledger goes, with known missing ranges in `gaps`: the ledger starts after sequence 1, facts out of bounds, the probe reported v1 `stuck`, or forwarding paused at the storage limit |
| `withdrawn` | The owner withdrew sharing; facts are deleted |

Which days are unknown, so carry `partial: true` (§ 4.5, § 6 step 11):

- While the state is `backfilling` or `catching_up`: every day, in the
  subject's `time_zone`, from the day containing `forwarded_through` (or
  from the day containing `first_t` when `forwarded_through` is `null`)
  through the projector's current day.
- For each gap with both ends known: every day the range `[from, to)`
  touches. An open-ended gap (`to` null) runs through the projector's
  current day. A gap with `from` null (`before_first_sequence`) marks no
  day; it is shown on the subject only, because its start is unknown.
- A coverage record whose owner is revoked while its state is not
  `complete`, `gap` or `withdrawn` is treated as `gap` from
  `forwarded_through` (reason `importer_revoked`, derived by readers, not
  written), because nothing will ever advance it. Making another Mac the
  importer (§ 8.1) clears this once its own coverage advances.

V1 promises only that forwarded history equals what the importer's ledger
holds. It does not prove the probe delivered everything to the importer;
that evidence is P2's.

### 8.6 Consent

Including a v1 machine in one Mac's totals (`remoteCostIncludedMachineIDs`)
is not consent to share its history. Sharing is a separate per-machine switch
on the importer, explained before it is turned on: the machine's usage
history, model names and its name will be readable by every device in the
group, including revoked devices' local copies made before revocation.
Turning it off, on any full Mac, writes a subject revision with
`sharing: false` (copying `importer`). From that revision on the projector
ignores the subject's legacy facts (§ 6 step 2) wherever they are held. Each
Mac that holds forwarded records for the subject, current or earlier
importer, deletes its own with tombstones when it sees the revision and sets
its coverage to `withdrawn`; another Mac cannot delete them for it. A bound
writer's v2 usage is not withdrawn (§ 6 step 11). Copies a
device already stored cannot be recalled from that device, and old clients
keep what they cached.

### 8.7 Retention

`usage_legacy_hour` does not follow the 400-day `usage_hour` rule
(`SyncUsagePublisher.swift:137–151`, `SyncUsageIndex.swift:194, 248–257`).
In V1 a forwarded fact stays while sharing is on, whatever its age; the index
must not expire `usage_legacy_facts` by age. Facts are removed only by
§ 8.3's cases. A fact that the importer's ledger keeps but that is older
than 400 days at the first backfill is forwarded like any other, so a
long-running probe's history does not start partially expired. Archived day
contributions (`archived_day`) are reserved for the phase that seals history.

## 9. Handoff contract

### 9.1 Fields

§ 4.7. The writer's own marker stays as the protocol defines it, in its
`device` record: `replaces: {"via", "hour"}` (`SyncUsage.swift:203–208`).

### 9.2 How H is fixed

1. A marker is valid when its device is an active `source` that writes
   `usage` (a writer, V2 § 4.1), `via` is a UUID, `hour` is a valid UTC hour,
   and `via` is the `legacy.producer` of a subject.
2. The projector writes `handoff/<via>/1` for the first valid marker it sees
   for a `via` with no contract, in the same publication as the manifest that
   first applies it, with `authority_claim` set to its current claim. That
   record is the contract. Its hour is H. A marker may name a past H (the
   probe's manual path, § 9.6); the contract records it the same way.
3. A contract is never changed. Successors of the projector inherit every
   handoff record whose `authority_claim` is on the selected claim chain
   (A2). For one `via` and `sequence`, the record under the lowest epoch on
   the chain wins; any other, including one written on a losing branch or
   by a publisher at a later epoch, is ignored and reported as a handoff
   conflict (§ 4.7). If a late branch changes the selected chain, the
   contract it selects is applied and the change is reported.
4. The contract is the binding. No subject revision is written for it; the
   legacy subject's `writer` field stays `null` (§ 4.6).

### 9.3 Conflicts

A conflict never takes the minimum or the maximum. It freezes and reports.

- A marker that differs from the contract (another writer, or the same
  writer with another hour), other than a successor accepted by § 9.4:
  ignored; the subject shows "Move conflict". A different claiming writer's
  events are held while its marker names the
  `via`; once its marker no longer does, they count as its own writer
  subject. The contract's writer keeps counting from its `start`.
- Two valid markers for one `via` with no contract yet: no contract is
  written; v1 facts keep counting without an upper bound; both writers'
  events are held. The user resolves on a full Mac by choosing the writer,
  which lets the projector write the contract.
- A Mac that reads a contract from `usage-summary` uses it instead of any
  marker.

### 9.4 Successor writers

The probe keeps H through rejoin; after revocation a replacement identity
starts at H if the old identity never sent usage, and otherwise at a replay
hour no earlier than H: the earliest hour of an ambiguous usage commit, or
the earlier of the last accepted usage hour and the earliest unacknowledged
changed hour (probe `docs/PROTOCOL-V2.md` lines 69–79). Its marker may name
H or that later hour; both are accepted here.

A valid marker from a new writer with the same `via` and an hour at or
after H, while the writer of the newest handoff record for that `via` is
revoked, gets `handoff/<via>/<n+1>` with `previous_writer`. A marker hour
before H is a conflict (§ 9.3). The record's `start` is fixed once, when it
is written:

`start = max(marker hour, the UTC hour after the one that contains the
previous writer's newest counted event)`,

where the previous writer's counted events are the events in its `usage`
records as verified at its roster `last` (a head, not a time), within its
own bounds (`t ≥` its `start`). From then on the previous writer counts for
`t <` the successor's `start`, the successor for `t ≥` it; the projector,
the Mac index and the reference reconciler read `start` from the record and
never re-derive it. Events with portable ids dedupe by § 6 step 5. The probe
documents that id-less events can overlap within the old identity's final
hour; when the successor's replay hour falls inside the previous writer's
counted range, the successor's events before `start` are dropped, and
id-less usage of the previous writer's final hour that it never delivered is
lost. That limit stays in V1. P2 replaces the rule with the probe's own
replay floor (question 9 in § 13).

### 9.5 Bounds at every layer

| Layer | Rule |
| --- | --- |
| Probe, v1 upload | Keeps uploading during grace, including late facts before H (P2 behaviour of the probe, already implemented) |
| Importer, v1 import | Imports everything idempotently, unchanged |
| Importer, forwarding | Forwards `t < H`; deletes forwarded facts with `t ≥ H` once the contract exists; counts them in `excluded.after_handoff` |
| Mac index | Applies the contract set when present: `via` records and legacy facts only `t < H`, each writer only `t ≥` its record's `start`. Without a contract: if exactly one distinct valid marker (same writer, same hour) names a `via`, it applies that marker; if more than one, it applies none, keeps v1 unbounded and holds every claiming writer (§ 9.3). The result does not depend on arrival order. This replaces the `min()` at `SyncUsageIndex.swift:211` and adds the writer lower bound beside `eligible` (`:185–187`) |
| Mac old path | `costContribution` returns replacements on both branches, so `RemoteUsageLedger.costSnapshots` cuts at H (`:551–552`) before adoption too. Replacements are read from the index independently of cost authority. Writer events still reach no total on this path (§ 1.1), so before adoption a bound machine's usage from H is in no total; § 7.3 and § 10.2 state this, and the cut ships with the projector (§ 11.7 step 4), not with the reader fixes alone |
| Projector | Re-checks every bound in § 6 step 3 regardless of what publishers did |
| Viewer | Applies nothing itself; it accepts only results whose manifest passes A8, and `handoff_digest` names the contracts applied |

### 9.6 Meeting P2

The probe has two paths (probe `docs/PROTOCOL-V2.md` lines 26–67):

- **v1 available.** Join schedules H at the second upcoming UTC hour,
  publishes the marker before any v2 usage, keeps v1 uploading through a
  grace period (six hours by default), publishes v2 usage only from H, and
  holds H fixed once the marker is accepted (lines 26–46, 69–79). V1 handles
  each part: a marker accepted before H fixes a future H and changes nothing
  until H; late v1 facts before H keep being forwarded during grace; facts
  at or after H stay in the importer's ledger for audit and leave the
  statistics; the writer's events count from H.
- **v1 unavailable.** When the v1 ledger or credentials are unreadable, or
  the v1 endpoint rejects the writer, the operator runs
  `migrate --from-hour` and may select the current hour or an earlier one
  (lines 48–67); legacy upload then stays stopped, with no grace period. The
  marker names a past H, and the importer may already have forwarded v1
  facts with `t ≥ H`. § 9.5's importer rule handles this: once the contract
  exists the importer deletes forwarded facts with `t ≥ H` and counts them in
  `excluded.after_handoff`, and the projector's own bound (§ 6 step 3)
  excludes them even before the importer's deletion arrives. The writer's
  events count from the past H.

In both paths the marker lies within the writer's `device` feed; at a reader
it can arrive after the writer's `usage`, which § 6 step 3 handles. P2 adds pairing-time approval
of the binding, a `sealed` coverage state proven against the probe's final
v1 sequence, grace reconciliation, and v1 revocation. Protocol § 14 must be
revised accordingly: it still says the probe stops v1 once its first v2
commit is accepted (V2.md lines 555–556), which the probe no longer does.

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
- Upgrade: a 1.12 store holds `usage-summary` records without payload.
  `rereadUnreadable` decodes payload-less records once per build only for
  `usage` and `session` (`SyncStore.swift:316`); the new build must add
  `usage-summary` there and raise `payloadReaderFormat` (`:300`), or a
  device upgraded from 1.12 shows nothing until the projector rewrites every
  record.
- Old full devices keep publishing `usage_cost_day`, `usage_token_day` and
  `usage_hour` unchanged; the projector needs them as inputs.

### 10.2 Expected differences

During a mixed-version period an old client keeps today's figures and a new
one shows the unified result. They differ by cross-device deduction on
viewers (§ 1.2), writers (§ 1.1) and forwarded v1 history (§ 1.4–1.5). No
derived result is written back into an old kind for old clients. Release
notes say so.

A new Mac before adoption differs too: with the old-path cut (§ 9.5), a v1
machine bound to a writer contributes only its usage before H, because the
v1 copy is cut at H and the writer is not yet counted (§ 1.1). Its usage
from H appears once the Mac adopts the unified result; until then the
machine is labelled "Moved to v2" (§ 7.3). Old clients keep counting the v1
copy unbounded and never count the writer.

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
6. A device upgraded from 1.12 decodes the `usage-summary` records it
   stored without payload.

## 11. Work list for V1

Land in this order. Kernel and Mac changes are in one repository but land as
separate pull requests; the Mac's publishing side ships switched off until
step 5.

### 11.1 `vibebar-protocol`

- § 4.1: add `usage-summary` `r` to the viewer role.
- § 12: the `usage-summary` collection and its five kinds;
  `usage_legacy_hour` and `usage_legacy_coverage`; the digests and labels of
  § 4.1; claim chain selection, manifest acceptance and the input watermark.
- § 14: replace "republishes as `usage_hour` with `via`" with forwarding as
  `usage_legacy_hour`; the handoff contract (first valid marker fixes H,
  conflicts freeze, bounds at every layer); the future-hour H and grace
  period the probe implements.
- Schemas for each kind, and vectors in Swift and Python: claim digest and
  chain selection (siblings, orphans, revoked publisher, epoch jump
  rejected), manifest acceptance and watermark (including the revoked-owner
  exception and the cold-reader predecessor check), `summary_digest`,
  `pricing_digest` over a sample table, a manifest at the 96 + 96 bound,
  legacy id and subject id derivation, handoff selection by
  `authority_claim` and epoch, successor `start`, and conflict.

### 11.2 Sync kernel (`Sources/VibeBarSyncKit`)

- `SyncCollection.usageSummary`; add it to `SyncRecord.known`, to
  `validatePayload` with the 32 KiB bound in `payloadLimit`, to
  `SyncJoinRole.viewerGrants` as `.read`, and to `rereadUnreadable` with a
  `payloadReaderFormat` bump.
- `SyncUsage.validatePayload`: accept `usage_legacy_hour` and
  `usage_legacy_coverage`; add both kinds to the identifier check in
  `submit` (`DeviceSyncEngine.swift:945`) and to the writer receipt list
  (`SyncStore.swift:821`).
- The validators for `usage_legacy_hour`, `usage_legacy_coverage` and every
  `usage-summary` kind return `nil` for any field error instead of throwing
  (§ 4.1), so one malformed record is stored without payload and skipped
  while the rest of the head stays visible. Existing kinds keep throwing.
  Fixture: a head with one malformed `usage_legacy_hour` beside valid
  `usage_hour` and `usage_cost_day` records, and a `usage-summary` head with
  one malformed day record; the stream stays `current` and the other
  records stay visible.
- New `SyncUsageSummary`: validators, digests, chain selection (A1–A2),
  manifest acceptance (A7–A8), handoff and subject derivation. Mac and
  iPhone share it.
- `SyncViewer.usageSummary()`: paged kind-filtered reads from the authority's
  records only, with `consistent` rescans; a store table for the last
  accepted manifest and day payloads and the adoption mark.
- Build for iOS (`AGENTS.md`).

### 11.3 Mac (`Sources/VibeBarCore`, `Sources/VibeBarApp`)

1. Reader fixes that help today's path too: the contract-or-single-marker
   rule instead of `min()` (§ 9.5); the writer lower bound. Replacements
   from the index on both branches of `costContribution` (the old-path cut
   at H) land with item 4, not here (§ 9.5).
2. `DeviceSyncEngine.currentCollections` adds `usage-summary`.
3. Index: `usage_legacy_facts`, `usage_legacy_coverage`, contracts, subjects;
   `usageIndexFormat` bump.
4. `UsageProjection` in `DeviceSync/`: inputs, writer and legacy
   normalisation and pricing (pricing moved out of `RemoteUsageLedger` into
   a shared function returning `nil` when unpriced), group and device output
   reusing `SyncCostAuthority` and `SyncTokenAuthority`, publisher, authority
   manager (claim, takeover, cleanup).
5. Forwarder inside `SyncUsagePublisher.publish`: journal, parts, coverage,
   Grok exclusion, difference report. `disable()` clears the whole `usage`
   collection (`SyncUsagePublisher.swift:101–112`), forwarded history
   included; the switch's description must say so.
6. Readers: adoption in `CostUsageService`, device overview, Usage and MCP
   authority days; custom selections through the shared projection code.
7. UI: unified-statistics switch, the statistics Mac and Take Over, history
   sharing per v1 machine with the consent text, difference report, state
   texts of § 7.3. Strings come from `vibe-bar-i18n`.
8. Reference reconciler in tests and a debug menu entry (§ 12.1).
9. `docs/device-sync-collections.md`: the new kinds and reader rules.

### 11.4 iPhone (`vibe-bar-ios`)

- Move the kernel pin to the commit that contains § 11.2.
- `MobileSyncModel` reads `usageSummary()`, falling back to `usageDays()`
  only before adoption.
- `UsageReport`: group records for totals; device records as per-device
  figures; subject names; the § 7.3 states. Strings in the screen catalogs.
- Snapshot and widgets: subject names privacy-sensitive.

### 11.5 Probe (`vibebar-probe`)

- V1: no behaviour change. Add a test that a writer accepts a roster listing
  `usage-summary` and still seals only to its granted collections.
- P2: the handoff checks of § 9.6 on both probe paths, and the final v1
  sequence as evidence. Verify, not change: the writer's retention cutoff
  already applies the later of the handoff floor and the rolling 400-day
  bound (`src/vibebar_probe/v2/client.py:828–829` at `91496c5`; probe
  `docs/PROTOCOL-V2.md` lines 170–171).

### 11.6 Relay

No change: it stores ciphertext and carries unknown collections. Check that
the hosted workspace and per-source storage limits (V2 § 8) leave room for:

- a second copy of day totals (group plus device views) in the projector's
  `usage-summary`;
- forwarded history per v1 producer in the importer's `usage`, which never
  expires in V1 (§ 8.7). Size it from real ledgers: facts per producer,
  bytes per fact in a `usage_legacy_hour` part (about 200 bytes of canonical
  JSON before encryption), growth per month. The § 4.9 example's 48,211
  facts is roughly 10 MB in one device's `usage`.

If a limit binds, § 8.3's storage-limit rule pauses forwarding and keeps the
importer's own usage syncing.

### 11.7 Order

1. Protocol text and vectors.
2. Kernel, with the iOS build.
3. Mac reader fixes (11.3 items 1–3), released on their own. The old-path
   cut at H is not among them (§ 9.5).
4. Mac projector, forwarder and readers, switched off, together with the
   old-path cut at H, so the release that cuts a bound machine's v1 copy is
   also the one that can count its writer once adopted.
5. iPhone pin and reader.
6. Mixed-version end-to-end run (§ 12.4); then turn the Mac side on in a
   release.
7. P2 probe work after V1 is stable.

## 12. Verification

### 12.1 Reference reconciler

A deliberately naive implementation, in the Mac test target and behind a
debug menu entry. It loads every input into memory and decides each event
and fact on its own: winners by V2 § 12's ranking, coverage tests, handoff
bounds, exclusion, pricing, bucketing, account rules. Its inputs are the raw
full `usage_cost_day`, `usage_token_day` and `usage_hour` records, writer
`usage_hour`, `usage_legacy_hour`, `usage_legacy_coverage`, subject and
handoff records, the group
scope and a fixed price table. It may reuse wire DTOs, day formatting and
the per-model price functions (themselves checked against hand-computed
amounts); it must not reuse the index's winner columns, the `usage_*_adjusted`
views, `SyncCostAuthority.table` or the projector's aggregation. It compares
its expected group and device records with the published ones per day, tool
and model, in integer micros and tokens. The debug entry asks for a closed
day window on large groups and reports how many records it loaded.

### 12.2 Fixtures

Each fixture is a fixed set of synthetic records with a hand-written expected
result. Each runs with arrival order, commit splitting and page boundaries
shuffled; for the same final roster, inputs, claim chain and rules, the
published result must be identical.

| Fixture | Expectation |
| --- | --- |
| Two full Macs share one portable id | Deducted once from the loser |
| Full and writer share one id, full has cost coverage and a day row | Writer copy not counted in cost |
| Same, full lacks cost coverage | Writer copy counted |
| Same, full has cost but not token coverage | `micros` and `tokens` not counted; `ledger_tokens` null for that tool and day (the full device has a cost row and no token coverage) |
| Same, full has token but not cost coverage | `micros` and `tokens` counted; not counted in `ledger_tokens` |
| A revoked full Mac that never had token coverage, with cost rows only on old days | Group `ledger_tokens` null only on those days and tools; set on every other day |
| Full device that lost a portable id to another full device | Its device view shows the request (unadjusted); the group counts it once |
| Two Macs on one Cursor account | Group counts the account once; each device view shows it in full |
| Legacy fact replayed and re-forwarded | No change |
| Legacy upsert changing amount, and one changing hour | Old contribution replaced; fact moves hour |
| Two importers with overlapping `lid`s | Each `lid` counts once, from the selected importer |
| Events at H − 1 s, H, H + 1 s from v1 and writer | v1 only before H, writer only from H |
| H on a day boundary, a month boundary and a DST change in the subject's zone | Day labels from the fixed zone |
| Grok total-only facts | Excluded; difference report equals their sum |
| Non-Grok total-only facts | Counted as unpriced tokens |
| Unknown model | Tokens counted, `unpriced_tokens` set, micros 0 |
| Projector Macs in two time zones | Identical legacy day labels |
| Takeover with identical inputs | Byte-identical day records |
| More than 20 models in a day | Top 20 kept, `models_truncated` |
| Writer with events before H (backfill after rejoin) | Excluded below H |
| Conflicting markers | Held, no contract, conflict reported; Mac index result identical whichever marker arrives first |
| Writer's `usage` head verified before its `device` head carrying `replaces` | Writer events held, no writer-subject record written; once the marker arrives, the contract is written and v1 is bounded at H, with no double count in any published result |
| Past-H marker (manual path) arriving after the v1 facts for those hours were forwarded | Forwarded facts with `t ≥ H` excluded by the projector at once and deleted by the importer; `excluded.after_handoff` equals their count; writer counted from H |
| Successor writer whose replay hour falls inside the previous writer's counted range | `start` = the hour after the previous writer's newest counted event; identical on projector, Mac index and reconciler |
| Legacy subject withdrawn after a contract | Legacy facts drop out; the writer's events from `start` stay in the group under the writer's UUID |
| Bound writer with sharing on | Writer not a separate subject in the group scope or `scope_digest`; counted once |
| One malformed `usage_legacy_hour` or `usage_summary_day` in a head | That record ignored; the rest of the head visible; stream `current` |
| Backfill half done | Days from `forwarded_through` to today marked `partial`, with zero-amount records where nothing else exists |

### 12.3 Fault injection

- Claim arrives before any manifest; manifest before its last day records.
- A `complete: false` publication interrupted, then resumed by the same Mac.
- Two full Macs take over the same parent concurrently, online and in two
  partitions.
- A reader receives an older input head after a newer one (A7).
- The taking-over Mac lacks one source's latest head.
- The projector is revoked mid-publication; an old projector comes back
  online.
- The projector is revoked with a `complete: false` `last`, then a new iPhone
  joins: it shows "Waiting for shared statistics", never zero, until a
  takeover publishes; existing readers keep their last complete result.
- A takeover whose first manifest is behind the predecessor's inputs: every
  existing reader rejects it (A7) and a new iPhone joining after the takeover
  rejects it too (A8 predecessor check).
- The importer is revoked mid-backfill: days from `forwarded_through` on are
  marked `partial` and the subject shows the gap.
- A forwarding commit hits the Relay's storage limit: the importer's own
  `usage_hour` and day records still publish; coverage shows the
  `storage_limit` gap.
- Partitioned takeovers both write `handoff/<via>/1` from different markers:
  after convergence one record wins by the selected chain and lowest epoch,
  the other is reported.
- The derived index is deleted and rebuilt from the sync database.
- A new iPhone joins with no cached result; a Mac reinstalls.
- A claim record missing, duplicated with another body (rejected by head
  rules), or naming a parent the reader has not seen.
- Withdrawal of sharing during a backfill.

Invariants asserted after each run:

1. No incomplete publication is ever shown.
2. A reader never moves to a result built on older inputs.
3. Unknown is never shown as zero.
4. Re-syncing the same records never changes a figure.
5. Each portable id contributes at most once to the group result, and each
   `lid` at most once.
6. For each subject, v1 facts counted are exactly `t < H` and writer events
   exactly `t ≥ H`.
7. Per tool and UTC hour, forwarded facts + `excluded.out_of_bounds` (+
   `excluded.after_handoff` once a contract exists) equal the ledger's facts,
   in count and in every token component (input, output, cache read, cache
   creation, reasoning, tool, total-only, request count). `context_size`
   facts are forwarded, so they are on the forwarded side.
8. For one manifest, Mac A, Mac B and the iPhone show the same integer
   micros and tokens per day label, tool and model.
9. Group records are never derived by adding device records.
10. Claim records are never overwritten or deleted.

### 12.4 Mixed-version end-to-end run

One group with a 1.12.x Mac, a new Mac as projector, a new Mac as reader, the
iPhone at `a9feea36`, a new iPhone and a v1 probe uploading throughout, on a
loopback Relay (`VIBEBAR_RELAY_SOURCE`). Check that the old devices keep
working; the new Macs and the new iPhone match per day and tool for the same
manifest; the projector role moves to the second Mac and the Linux history
stays the same; a new iPhone joining from nothing matches again. Then one
real Linux host still on v1: its forwarded history reconciles with its
importer's ledger and with the reference reconciler, before and after a
takeover.

## 13. Open questions

Each has a recommended answer that V1 implements unless decided otherwise.

1. **Time zone of a writer subject with no v1 past.** The decisions fix the
   zone only for history-sharing subjects. *Recommended:* the projector's
   zone when it first counts the writer, after § 6 step 3 has verified the
   writer's `device` head without `replaces`, written as revision 1 of a
   `writer` subject record. The probe's own zone defaults to UTC (probe
   `docs/PROTOCOL-V2.md` lines 168–169), which would surprise most users.
2. **Request counts in day records.** Full-device day records carry none,
   and viewers index no detail. *Recommended:* no `requests` field in V1; Mac
   request counts stay detail-derived.
3. **Total-only facts from tools other than Grok.** The probe's v2 reader
   drops every total-only fact, not only Grok's (probe
   `src/vibebar_probe/v2/local.py:142`). *Recommended:* count them in V1 as
   unpriced tokens, as the Mac counts them today, and settle each tool's
   meaning with the probe in P2 before v2 replaces v1.
4. **Facts from superseded source generations.** The Mac counts them today
   (§ 1.6). *Recommended:* keep parity in V1, carry `g` so P2 can decide with
   evidence from the probe.
5. **Long-term size of forwarded history.** *Recommended:* no expiry in V1;
   measure real hosts; archived days in the sealing phase.
6. **Storage of device views.** Group plus device views roughly double the
   day records full devices already publish. *Recommended:* publish both for
   the full history; revisit if the hosted Relay's limits (V2 § 8) bind.
7. **First projector.** *Recommended:* the Mac on which the user turns the
   feature on, suggesting the importer when one exists; only one Mac shows
   the offer at a time once a claim exists.
8. **Custom scope as a group policy.** Local exclusions are personal today.
   *Recommended:* the group scope is everything; a Mac with exclusions shows
   its own custom total, labelled. A shared group policy can come later with
   a new `projection_version` if needed.
9. **Successor writer start.** § 9.4 approximates the start of a replacement
   writer. *Recommended:* in P2, have the probe publish its replay floor in
   its `device` record and use it as the successor's start.
10. **Readers of `via` usage_hour.** No client writes them (§ 1.4).
    *Recommended:* keep reader support and the H bound for compatibility;
    stop documenting the write path in § 14.
11. **Takeover without the predecessor's price table.** *Recommended:* allow
    it only after the user confirms a reprice (A4 (e)); show the change in the
    difference view. Shipping price tables with history is later work.
12. **Freshness threshold.** *Recommended:* 1,200 seconds of the reader's
    connected time (§ 7.3), matching the viewer's default quota stale bound
    (`docs/device-sync-collections.md` lines 147–149).
