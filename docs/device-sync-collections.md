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

The HMAC key is the generation-1 quota scalar. The message uses v2
length-prefixed fields: `vibebar/v2/quota-account`, provider ID and one of
(`provider-id`, provider's account identifier), (`email`, trimmed and
lowercased mailbox), or (`device-local`, device UUID, local account ID).
Generation 1 keeps correlation stable across a key rotation. Devices that
lack a portable identity do not merge their accounts. Neither the input
identity nor provider credentials are sent. Labels with email addresses,
UUIDs or recognizable credentials are dropped. Provider extras and error
strings stay local. Plaintext is capped at 400 KiB.

The newest fetch time wins within a matching provider and account. A local
copy wins a tie and device UUID breaks remaining ties. Publishing an
unchanged set is a no-op. A timestamp alone does not trigger publication.
Ordinary updates wait at least 60 seconds since publication. Removed
accounts bypass that wait. Disabling quota publishing deletes its record.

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
