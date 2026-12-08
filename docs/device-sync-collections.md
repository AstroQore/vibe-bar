# Device Sync v2 collection payloads

These payloads sit inside the v2 authenticated record envelope. Each object
has integer `schema: 1` and an open `kind`. Dates are integer Unix seconds
in UTC. Optional fields use JSON `null` unless specified otherwise.
Readers ignore unknown kinds and fields. A writer controls only its own
records. The record owner from the verified envelope is authoritative.

A full member adds missing collections at generation 1 and grants every
active full member `rw`. The same roster transaction carries exactly the
packets for those readers and recovery. On conflict, read the verified
chain and add only the names still missing. Leave the source grants and
revoked entries unchanged.

## `quota`

One logical identifier, `quota`, per device. Kind `quota_snapshot`:

| Field | Shape |
| --- | --- |
| `published_at` | The writer's wall time when preparing the snapshot |
| `accounts` | Up to 256 account objects |
| `accounts[].provider` | Quota-axis ToolType ID |
| `accounts[].account` | 32-byte HMAC, unpadded base64url |
| `accounts[].fetched_at` | Time of the successful observation |
| `accounts[].plan` | Label, up to 96 UTF-8 bytes, or null |
| `accounts[].buckets` | Up to 128 bucket objects |
| `buckets[].id`, `title`, `short_label`, `group_title` | Bucket ID and labels, at most 160 bytes except short label (80) |
| `buckets[].used_ppm` | Used fraction in parts per million, 0–1,000,000, or null |
| `buckets[].reset_at`, `window_seconds` | Reported reset time and duration, or null |
| `buckets[].not_started` | Boolean |
| `buckets[].rolling_reset` | Optional boolean, defaults to false |

The HMAC key is the generation-1 quota scalar. The message uses v2
length-prefixed fields: `vibebar/v2/quota-account`, provider ID and one of
(`provider-id`, provider's account identifier), (`email`, trimmed and
lowercased mailbox), or (`device-local`, device UUID, local account ID).
Generation 1 keeps correlation stable across a key rotation. Devices that
lack a portable identity do not merge their accounts. Neither the input
identity nor provider credentials are sent. Labels with email addresses,
UUIDs or recognizable credentials are dropped. Provider extras and error
strings stay local. Plaintext is capped at 400 KiB.

The newest fetch time wins within a matching provider and account. The
lexically lower device UUID breaks ties at wire-second resolution. A
new fetch time is a change even if the percentages are unchanged.
Ordinary updates wait at least 60 seconds since publication. Removed
accounts bypass that wait. Disabling quota publishing deletes its record.

## `quota-forecast`

Kind `quota_forecast_lane`. Each writer owns at most 256 live records.
The identifier is the unpadded base64url SHA-256 of the v2 length-prefixed
provider, quota account HMAC and bucket ID. The separate collection allows
older clients to keep reading the single-record `quota` collection.
It uses the existing quota scope for publication, reads, status and removal.
Accounts without a portable provider ID or email do not publish lanes.

| Field | Shape |
| --- | --- |
| `provider`, `account`, `bucket` | Same provider, account HMAC and bucket ID as `quota` |
| `points` | Rows of sampled time, used ppm, reported reset time or 0, window seconds or 0 |
| `cycles` | Rows of observed end, start or 0, first and last read times, completion time, peak ppm, window seconds or 0, and the last advertised reset time |

Writers send only changed lanes, up to eight per commit, and tombstone
removed lanes. Disabling quota sync also resets the writer's forecast
collection. Each lane is capped at 48 KiB, 577 point rows and 64 completed
cycles. Sample slots are UTC and use the fill timeline's window classes.
Retain 2 days at 5-minute density for windows up to 6 hours, 21 days at
hourly density for windows up to 8 days, 90 days at 6-hour density for
windows up to 45 days, and 112 days at daily density for other windows.
Cutoffs are aligned to UTC midnight. Cycles retain up to 112 previous UTC
days and the current day, within the row cap. Local retention can shorten
what a writer has available.

Readers cap record sizes and counts, reject invalid percentages, dates
and durations, and discard future sample and completion times. The latest
read wins a slot, with a stable value tie-breaker. An overlapping
completion from the same advertised window is one cycle. Longer observed
coverage, then peak usage and stable value order choose its representative.
Merged evidence is cached by verified collection revisions, membership
and local input. Only a matching quota account and bucket can use a lane.

Shared forecasts use the selected snapshot's fetch time and a UTC calendar.
They expire at the existing reset boundary, including the surface's existing
grace policy. When the usage scope is also enabled, both activity inputs
come from the Usage page's deduplicated all-device detail slots over 30 UTC
days, cached by ledger revision and UTC day. Folded daily rollups lack the
timestamps needed by that projection. Disabling quota sync restores the
local snapshot, sampling, cycles, activity and calendar.

## `session`

Kind `session_block`. Identifier is
`<harness>/<UTC epoch day>/<SHA-256 first nibble>/<part>`; hash the
v2 length-prefixed provider and session ID. Parts in a partition are sorted
by those fields. The payload has `id`, `harness`, `day` and up to 64 `sessions`, at most 512 KiB per block.
Session objects contain `provider`, `session_id`, `active_at`, optional
`created_at`, `title`, `project`, `model`, `messages` and `tokens`, and
boolean `has_transcript`. The boolean advertises eligibility for sharing a
body. Delivery depends on the originating device and the shared budget.
Paths under the originating home use `~`. Source paths and indexed
excerpts are absent. The time window uses session activity, falling back
to creation. It covers 90 days. Token totals come from retained local request detail with a matching session ID; unknown counts are null.

Remote projections are derived from verified heads. A matching local
(provider, session ID) suppresses the remote copy, even when a filter
could otherwise expose it. Among peers, newest activity wins and the
lowest device UUID breaks ties. Remote search matches title, project,
model, and ID. Local search continues to use the existing native index,
including indexed messages when enabled. Exclusions withhold the entire
session and its transcript. Disabling publication resets the collection.

## `transcript`

Kind `transcript`, identifier `body/<provider>/<session_id>`. Fields are
`provider`, `session_id`, `active_at`, boolean `excerpt`, and an ordered
`messages` array of `role`, `text` and optional `at`. Roles are `user`,
`assistant` and `tool`. Indices are zero-based positions in the compact
transcript. Redact credentials before clipping and strip system, thinking
and other messages. Use up to 200 messages, 8 KiB of UTF-8 text per user or
assistant message, 1 KiB per tool preview, and 96 KiB combined text. The
canonical plaintext is capped at 640 KiB and fits one v2 record after
zlib, sealing and base64; schema 1 uses one complete excerpt, with no
multipart reassembly. Shared records older than 90 days are removed by
the publisher and filtered by the reader.

The publication budget is 64 MiB of canonical payload bytes by default,
per device, for pre-push and requests combined. Favor recent activity in
pre-push. On-demand publications can displace older allocations and stay
pinned until the request's expiration when possible. Disabling sharing
resets the transcript collection. A receiving UI renders content as
untrusted data only. MCP can page and search the compact copy. Its `full`
option does not expand the shared excerpt into the original log.

When the bounded source read reaches the end but the compact copy exceeds
its message or text budget, retain up to 100 eligible messages and 48 KiB
of text at each end. The optional `coverage` object carries `mode`
(`headAndTail` or `headOnly`), `head`, `tail`, and `omitted` (null when
the bounded parser could not reach EOF). Excerpt indices remain contiguous
across the omission. MCP returns that metadata under `remoteCoverage`.

## `request`

A request has kind `transcript_request` and identifier `request/<nonce>`.
Fields are a UUID `nonce`, target device UUID `device`, `provider`,
`session_id` and `expires` (ten minutes after creation). The target
looks up the exact ID in its local index and applies sharing, retention
and directory rules. It never opens a path from a request.

A reply has kind `transcript_response` and identifier
`response/<recipient>/<nonce>`. It has `nonce`, requesting device UUID
`recipient`, `expires` copied from the request, and `status` equal to
`available`, `sharing_disabled` or `not_found`. The requester trusts
the reply only when its verified owner matches the target. Availability
only resolves when the transcript itself has arrived. The requester
tombstones consumed or expired requests, and the responder tombstones
expired replies. Blocking calls wait at most 20 seconds and reuse the
same outstanding request until it resolves or expires.

## Range status and aggregation

The presentation exposes enabled ranges and their last verified receipt,
last acknowledged publication, record count and bytes, pending work,
schedule and typed error. New ranges can be identified by strings through
`DeviceSyncRange` and registered with their own service. All preferences
live inside the existing `deviceSync` top-level settings object under the
shared settings writer contract.

`CostUsageService.deviceSyncOverview` returns the same cached total
as the existing cost overview and splits its included inputs using the
same aggregation machinery. The device split keeps the current Mac,
deduplicated sync peers and the legacy Probe contribution distinct.
Usage source-hour tracking starts lazily for an enrolled, active
publisher. A first pass or a directory-policy change still checks the
whole retained detail window. Ordinary changes revisit only affected UTC
hours. The hour journal is connection-local and a restart rebuilds it.
