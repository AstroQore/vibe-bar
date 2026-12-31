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

## Viewer devices

A phone joins as a viewer. Its sealed pairing request carries
`kind: "viewer"`; the approving full device writes a roster entry of kind
`source` with these grants, limited to the collections that exist:
`device` and `request` `rw`; `quota`, `quota-forecast`, `usage`, `session`
and `transcript` `r`. The roster wire and Relay know only `full` and
`source`, so neither changes. A full device older than this role rejects
the request as `device_kind`. A viewer is recognized afterwards as a
source entry that reads `device` and does not write `usage`; a full
device that adds one of the collections above grants it to viewers in the
same roster version. A viewer writes its presence (`platform: "ios"`, no
sources) and transcript requests, holds no provider credential and
publishes no quota, usage, session or library records.

A viewer's daily usage totals come from `usage_cost_day` and
`usage_token_day` alone. It keeps no request index, so requests that two
devices both logged are not deducted there as they are on a Mac.

A viewer never opens a record it does not need. It reads the day records
a page at a time, selecting them in SQLite by their top-level `kind` and
skipping any payload over 32 KiB (`SyncCollection.usageDayPayloadLimit`)
on its length, so `usage_hour` request detail is never parsed for a day
total. Session blocks are read the same way within their 512 KiB bound,
transcripts within 640 KiB a few at a time, and request answers within
16 KiB, 16 per page, paging on until the answer naming the request's
nonce is found. A day record larger than its bound is ignored; the Mac's
writer stays far below it (20 model rows at most).

Pages are separate reads, so a feed page applied between two of them could
leave a reader with half of a device's old records and half of its new
ones. Each paged read therefore compares the collection's verified
revision and every owner's visible head before and after the scan; when
they changed it scans again, at most twice more, then keeps the last scan.

## Writer devices

A Linux probe joins with `kind: "source"`. Without other grants the
approving full device gives it `device` and `usage` `w`, limited to the
collections that exist, and nothing to read; the probe refuses any other
grant set. It is recognized afterwards as a source entry that writes
`usage` and reads no collection (`SyncDeviceRole.writer`), and the device
list tags it apart from full and viewer devices. Its `app_version` is the
probe's version. Its usage hours carry `via: null` and rank below a full
device's for the same event id. A probe migrating from the previous remote
feature announces `replaces: {via, hour}` in its `device` record; readers
then drop that `via`'s records from that UTC hour on, so the handed-off
usage counts once.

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
| `accounts[].buckets` | Up to 128 bucket objects. An account may carry a wallet with an empty bucket array |
| `buckets[].id`, `title`, `short_label`, `group_title` | Bucket ID and labels, at most 160 bytes except short label (80) |
| `buckets[].used_ppm` | Used fraction in parts per million, 0–1,000,000, or null |
| `buckets[].reset_at`, `window_seconds` | Reported reset time and duration, or null |
| `buckets[].grant_expires_at` | Optional final Duet grant expiry in Unix seconds, independent of the next reset. |
| `buckets[].not_started` | Boolean |
| `buckets[].rolling_reset` | Optional boolean, defaults to false |
| `buckets[].shares` | Optional product split of the used part, omitted when there is none or `used_ppm` is null; see below |
| `accounts[].plan_label` | Optional stable plan badge, projected from the writer's settings and reading; 1–96 UTF-8 bytes |
| `accounts[].state` | Optional refresh state: `ok`, `stale`, `refresh_failed` or `needs_sign_in` |
| `accounts[].last_attempt_at` | Optional time of the writer's last refresh attempt, successful or not |
| `accounts[].device_local` | Optional `true` when the account HMAC is `device-local` (see below); omitted otherwise |
| `accounts[].credits` | Optional API or subscription wallets with separately timed balance and spend |
| `accounts[].reset_credits` | Optional reset-credit inventory with its own observation time |
| `buckets[].money` | Optional monetary or credit-denominated limit and remaining balance for this reading |
| `presentation` | Optional record-level object: how the writer arranges its quota surfaces; see below |
| `shared_pool` | Optional record-level object: which of the record's rows the writer draws as one shared pool; see below |

`credits` carries up to eight wallets, one per `class` (`subscription` or
`api`) and `unit`. Each has its own `observed_at` and at least one of a
total, a grant list, or monthly spend. A signed total can represent debt.
Inconsistent topped-up and granted subtotals drop independently of the total.
Grants are sorted by expiry, with undated grants last, and limited to 32.
Monthly spend carries its own observation time and a provider-reported period
start. Grant identifiers, names, scope, billing links, and credit history stay
on the device.

`reset_credits` carries `observed_at`, `available` (0–1,000), and an optional
`credits` array of at most 32 entries and no more than `available`. Each
entry carries a scheduled `expires_at`, sorted ascending, and may name up to
128 distinct bucket IDs in `clears`. Unknown bucket IDs are removed from
`clears` and an emptied `clears` is omitted. A malformed inventory time or
count drops the object. A malformed list drops only the expiry detail.

`money` carries `unit` (`credits` or three uppercase ASCII letters),
`observed_at`, `limit_micros` (1–10¹³) and `remaining_micros` (0 through
the limit). Amounts are integer millionths. Both observation times must be
in 1…now + 300. A bucket's final wire `used_ppm` must satisfy
`abs((limit_micros - remaining_micros) * 1_000_000 - used_ppm * limit_micros) <= 5_000 * limit_micros`.
A null percentage or a failed check drops only `money`.

Each amount uses the time its source reported it. The projector accepts
observations up to 30 days old. A carried reset inventory keeps its observed
count and expiry detail, so the reader can apply per-credit expiry itself.
The publisher also leaves window expiry to the reader. Bucket amounts require
an explicit currency or provider credits and a measured, in-range value.
The publisher checks the final integer percentage after rounding.

Amount content changes qualify for publication under the usual 60-second
throttle. When content is identical, its observation time qualifies only
when it advances by more than six hours from the last acknowledged payload.
The Mac projects and reconciles eligible readings before selecting the newest
256 distinct account tags by effective `fetched_at`. The amount-bearing
record and its amount-free fallback use that same selection. Withdrawal
strips amount fields and refits the saved selection. Turning quota sync off
takes the deletion path.

Changing account tags breaks amount continuity, even through an intermediate
device-local tag. The quota record removes the old tag and adds the new one
together. An unambiguous Codex account switch also commits the replacement
atomically when automatic discovery changes the local slot ID.

The Mac derives the tag from the generation-1 quota key and the available
identity evidence. A provider account ID takes precedence over a trusted
email. Email uses Unicode whitespace trimming and default lowercase mapping.
A reading without trusted portable evidence uses the device ID and local
account ID. Claude subscription readings use the normalized trusted
mailbox, or a device-local tag when no trusted mailbox is available. Web
and OAuth/CLI readings of the same mailbox use the same tag. As on the
current main branch, this can merge readings from different Claude
organizations that share one mailbox. Organization tags remain supported
by the protocol and can be enabled once the OAuth/CLI sources also provide
an organization ID. Publication, peer matching, forecast lanes,
shared-pool rows and capacity receipts share the same identity rule.

From the previous shipped percentage publisher, eligible email tags can
change where the previous normalization differed. The complete snapshot replaces
the old tag and updates the new tag, shares and pool references together. Peers
using different evidence may temporarily show separate rows. Forecast lanes
are incremental and reconcile in their own collection. History stays under
the local account and bucket IDs. The publisher collects new trusted evidence
for a changed tag before publishing forecast evidence under it. Usage records
keep their own attribution keys, and capacity attribution compares the new
quota tag with each peer's current receipt.

### Consent and withdrawal

`deviceSync.quotaAmountsConsent` is per installation. It is `unasked`,
`declined` or `agreed`. Missing values read as `unasked`. Only `agreed`
allows the publisher to include amounts while quota sync is enabled. Turning
quota sync off deletes its snapshot and preserves this choice. An older
client rewriting the preference object without the key withdraws consent.
Amounts can be read by every device holding the quota key. Logs, diagnostics
and remote MCP quota output carry no amount fields.

A withdrawal bypasses the usual publication delay and has priority over
new publications in every collection. An unsent amount-bearing envelope is
atomically replaced at its reserved head. If a request may have reached the
Relay, retry its exact bytes first. A stale generation, roster conflict or
a Relay response of 507 with `storage_pressure` allows the writer to discard
the rejected envelope and build a replacement. Other 507 responses leave
the outcome unknown. An identity conflict stops writing.

The outbox records whether a transport attempt was made. A missing attempt
marker is treated as unknown. The sync store records potential exposure before
transport. It records explicit withdrawal or deletion before restoring the
sync identity. A deletion intent stays pending until a deletion is
acknowledged, even if an older amount-free update is acknowledged first. The replacement
fits the complete amount-free candidate independently. If that candidate
cannot be published, the writer sends a deletion. A publisher resumes the work
after reconnect or restart. A confirmed storage rejection of a withdrawal retries with fewer shares, then a
deletion if needed. Entering Privacy Mode pauses normal sync and defers
label migration. An owed withdrawal can open the engine for a single
attempt and release the store between attempts. These attempts back off
while privacy remains enabled. Turning quota sync off also withdraws the
published record during the pause.

### Publication labels

Plan and bucket labels carry stable plan, model and window information.
OpenRouter key labels and OpenRouter, Kiro and Kilo usage figures are removed.
Kilo preserves its tier and top-up state. MiniMax keeps window labels and
model IDs. Claude Daily Routines keeps the window name. Warp keeps its
unlimited and no-active-plan states. Muse Agent keeps the tier and drops the
top-up row. Empty `plan` and `group_title` fields are null. An empty
`plan_label` is omitted. This projection applies to both consent states.

Codex publishes amounts only when the bearer reading's account matches the
provider ID used in the tag. Cookie usage and reset responses lack that
binding, so their wallet and reset observations remain local. The percentage
path still publishes the bucket readings from its existing fallback.

`shares` is an array of at most 16 objects `{"label": String, "used_ppm":
Int}`, from the same observation as the bucket's percentage. Each
`used_ppm` is points of the bucket's window in parts per million, the
bucket's own unit (0–1,000,000), not a fraction of what was used: the
entries sum to about the bucket's `used_ppm`, which keeps the round trip
from the in-memory `QuotaBucketShare.usedPercent` exact. The sum may exceed
the bucket's `used_ppm` by at most 20,000 (two points), because providers
round the headline and the split separately. A label must pass the
bucket-label rule (no control or format characters, no `@`, no UUID,
nothing credential-shaped) at 48 UTF-8 bytes.

Labels form a closed vocabulary, `QuotaShareVocabulary.syncLabels` in
`VibeBarSyncKit`: the Codex surfaces (`Desktop app`, `CLI`, `Exec`,
`IDE extensions`, `Web`, `Mobile`, `ChatGPT Work`, `GitHub code review`,
`Integrations`, `SDK`, `Unknown`), the X Subscription products (`API`,
`Chat`, `Imagine`, `Voice`, `Grok Build`, `Grok Bot`, `Bugbot`,
`Cursor`; the legacy `Build` is sent as `Grok Build`), the Claude products (`Claude
Code`, `Chats`, `Cowork`) and `Other`. Matching is case-insensitive and
yields the listed spelling. A publisher sums every other label — Claude's
server-provided names, Grok's pass-through of a product it does not know —
into one `Other` entry, merges repeats, drops zero entries and, past 16
entries, folds the smallest into `Other`; no account, mailbox,
organisation or project name reaches the wire. A reader applies the same
fold to whatever it receives, so a newer or misbehaving publisher cannot
make it display arbitrary text.

A malformed `shares` value — not an array, more than 16 entries, a
non-object entry, a missing, oversized or unsafe label, a `used_ppm` that is
not an integer in range, a sum above the tolerance, or shares on a bucket
whose `used_ppm` is null — drops only the shares; the bucket is kept.
This tolerance applies to a payload that is valid protocol JSON. A value
the protocol's JSON does not allow anywhere, such as a fractional number or
an integer out of range, fails the whole record when it is opened, as it
does in any other field.
(`grant_expires_at`, by contrast, invalidates its bucket.) Older readers
ignore the key. A Mac drawing another
device's percentage draws that observation's shares, or none; when it keeps
its own measurement of the same cycle because the observation carried no
percentage, it keeps its own split and never attaches the peer's.

### Optional presentation additions

A writer may add how it presents its quota, so a viewer orders, groups
and titles a row exactly as that Mac does. Every addition is optional and
omitted when absent: an older reader ignores the keys, and an older writer
simply sends none. A malformed addition is dropped on its own; the
account, its buckets and the record stay.

`presentation` is an object of at most 8 KiB:

| Field | Shape |
| --- | --- |
| `core_order` | Up to 64 ToolType IDs (each at most 64 bytes): the Overview's company representatives in the user's order |
| `visible_core` | Up to 64 ToolType IDs: company representatives the Overview shows |
| `misc_order` | Up to 64 ToolType IDs: Misc-page providers in the user's order |
| `visible_misc` | Up to 64 ToolType IDs: Misc-page providers the Misc page shows |
| `display_mode` | `used` or `remaining`: the figure the writer's bars show |
| `stale_after_seconds` | Integer 60–604,800: the writer's stale bound, `max(300, 2 × refresh interval)` |
| `hidden_providers` | Up to 64 quota-provider ToolType IDs the writer hides on their own although their company or page is shown (ChatGPT Chat while its own switch is off); a viewer places their accounts with the ones the Mac does not show |

Each field is optional. A list that is not an array of strings within
those bounds is dropped; an unknown ID inside a valid list is skipped, so
a newer writer's companies do not void the order. A reader maps a core ID
to its company representative, drops duplicates, and completes an order
with the companies or providers it does not name, in the default order.
The object is ignored when it is not an object, exceeds 8 KiB, or leaves
no usable field. An explicit empty `visible_core` or `visible_misc` list
is usable and hides every provider in that section. When several devices
publish a presentation, a viewer ranks choices by the newest `published_at`,
then the lower device UUID. Without a presentation a viewer uses the Mac's
defaults: the default company and Misc orders, everything visible, remaining
shown, and a stale bound of 1,200 seconds (twice the default 600-second refresh).

An empty `presentation` object carries no arrangement. The presence of the
key marks a writer that flags its `device_local` accounts, even when the
value supplies no usable display choices.

The account additions carry no error text: `state` is a closed
vocabulary, and the reason behind `refresh_failed` or `needs_sign_in`
stays on the writer. `plan_label` follows the bucket-label rule at 96
bytes and, because a custom badge is free text, also contains no path
separator (`/` or `\`), does not start with `~`, and is a single line; a
writer does not publish a badge that fails, and a reader drops it, so the
viewer formats `plan` instead. `last_attempt_at` must lie in 1…now + 300,
and a change to it alone does not make a writer commit: it is written
only beside another change to the record. `device_local` is read
only as `true`. `stale` means the last refresh did not fail but the
reading was older than the writer's stale bound when published; a reader
also treats a reading older than `stale_after_seconds` as stale.

`presentation.hidden_buckets` optionally lists up to 64
`{"provider", "bucket"}` or `{"provider", "group"}` objects. It sorts by
provider, bucket before group, then label. `presentation.hidden_amounts`
optionally lists up to 32 `{"provider", "class"}` objects, sorted by provider
and class. Classes are `subscription_credits`, `api_credits`, `reset_credits`
and `extra_usage`. Both orders use UTF-8 bytes, with no duplicates. Empty
configurations omit the list keys and keep the presentation object. A malformed,
oversized, unsorted or repeated list is removed as a unit. An unknown provider
or amount class is skipped after the list has passed validation.

Fit a `presentation` object to 8 KiB first. Fitting preserves an absent or
non-object value. Process `hidden_buckets`, `hidden_amounts`, `hidden_providers`,
`visible_misc`, `misc_order`, `visible_core`, then `core_order`. Remove hiding
and order entries from the end one at a time, checking the size after each
removal. Remove a visibility allowlist as a whole, which restores default
visibility for that section. If the full record then exceeds 400 KiB, remove all bucket
`shares` and `window_estimate`. If it still exceeds 400 KiB, remove all
account `credits` and `reset_credits`, bucket `money`, and both hidden lists.
The presentation object and `device_local` flags survive both reductions.
If the record still exceeds 400 KiB, delete the previous record.

A writer rebuilds the snapshot from its current automatically polled accounts,
including core accounts hidden on the Overview. When there are more than 256
eligible accounts, the Mac keeps the newest by `fetched_at`, breaking ties by
ascending provider then account tag. It resolves shared-pool references
against those selected accounts. An account missing from the
current probe is withdrawn, including when its credentials are temporarily
unavailable. Writers and the Mac sync reader cap quota snapshots at 30 days
from their fetched_at.

### Viewer amount selection

The viewer keeps the first 256 account entries and the first 128 bucket
entries per account. The first structurally valid occurrence of an ID wins
within its list. Readings up to five minutes ahead are admitted, and
readings older than 30 days are discarded. A missing or invalid
`published_at` ranks oldest for account selection and excludes the
presentation choices.

Within a portable provider and account tag, the newest `fetched_at` wins,
then the newest `published_at`, then the lower device ID. Unmarked and
device-local readings compete only within their device. The public
snapshot keeps one row per provider and tag when scopes collide and
carries amounts only from the chosen scope. Bucket money belongs to the
winning reading. Each wallet class and unit selects its balance and spend
separately by observation time, and the newest usable reset inventory
replaces the whole older inventory, including when the newer count is zero.
The cached snapshot retains eligible candidates so the layout can reselect
when a winner or its carrying reading ages out. Amount
ties go to the lower device ID. Matching estimates retain their source
device and each source bucket's own reset. Invalid estimate cost is
discarded independently of the token estimate.

The layout applies the current presentation's hidden buckets and amount
classes. A reset credit's reach uses the bucket labels from the reading
that carried it. Expired reset credits reduce the displayed count, and
expired grants leave the provider's total intact. Amounts expire after 30
days, at their bucket reset, or, for spend, at the period start plus 31 days,
whichever applies first. The current-age bound is 24 hours inclusive.
Money in a row and its chosen estimate are current. Usable older balances,
spend and inventories carry their observation time for display. A fold
retains account amounts per reading, and an account can appear with
amounts alone.

### Display folding

`SyncQuotaLayout.folded` first compares readings with the same provider,
plan and bucket IDs. A pair corroborates only when all comparable resets
agree within 60 seconds and at least one bucket agrees. Rolling and
not-started buckets are skipped. A window that starts or ends between
observations can explain a missing or changed reset. Two adjacent
boundaries may overlap by up to 60 seconds to allow for rounding.
The observation interval also allows 60 seconds of rounding at either end.
A crossed window supplies no evidence of agreement, even for short windows
or when a window length is missing. Equal observation times are ordered by
account ID for comparison. Otherwise eligible readings from distinct accounts
with the same plan, quota buckets and calendar-aligned resets fold into one
row, even if one device slept through a window, because those readings are
indistinguishable from two readings of one account.

Each connected component folds only if every pair corroborates and
each account's reader devices are disjoint from the others, including
devices whose readings lost snapshot selection. A component can contain
at most one portable tag, recognized by an unflagged reading from a device
that sends a `presentation` key and has reader-device provenance.
Use `SyncViewQuota.with(accounts:)` when filtering the snapshot to preserve
that provenance. Without it, the portable reading stays separate. Local
readings are flagged `device_local: true`. An outside reading also blocks
a fold if it cannot be ruled out and shares a reader device with the
component or would introduce a second portable tag. Different resets for
two still-active windows can rule out an outside reading.

Rows are ordered by account ID and draw the newest reading (the lower
device ID breaks a tie). The display tag is the portable tag when present,
otherwise the smallest local tag. Group membership changes can change
the display ID. Resolve saved limit IDs through `resolveLimitID` on the
current layout (or on a fold before layout) using any tag the group still
contains. `allAccountIDs` exposes the available aliases.

Pass filtered folds to `make(foldedAccounts:...)` to preserve the original
readings. `Member.sharedPool` gives the applied pool and
`matchesAccountID` matches its references through any alias.
For forecasts use `Member.forecast`: it uses the identity reading and that
reading's own bucket with its lanes. For a local row or a different
displayed window it uses the newer bucket for a cold start with no lanes.
Cold starts use the caller's activity data. A failed fallback preserves
the portable reading's history for details. For other account-level
quantities use the original `identityReading`.

When iPhone upgrades the kernel pin, remove `QuotaReadings.folded` in the
same change and apply folding once through the kernel. Use
`resolveLimitID` for saved selections, `Member.forecast` for predictions,
and `matchesAccountID` for shared-pool references.

### Shared pool

`shared_pool` is the writer's own decision that several of its rows read
one pool, so a viewer draws the pool once as that Mac does instead of
re-deriving the decision. On the Mac it is the SpaceXSI card's: on The X
Subscription (or the legacy Grok and unified-Cursor pairing) Grok's Weekly
is drawn once under "X Subscription" and Cursor's account is not drawn;
otherwise, when Cursor's `grok_bot_weekly` is Grok's live Weekly, Cursor's
Grok Bot row is not drawn. An object of at most 2 KiB:

| Field | Shape |
| --- | --- |
| `row` | `{"provider", "account", "bucket"}`: the row drawn for the pool |
| `percent_from` | Optional `{"provider", "account", "bucket"}`: a finer reading of the same pool whose `used_ppm` is drawn on `row`; its account's plan badge stands in when `row`'s account has none |
| `members` | Up to 8 `{"provider", "account"}` or `{"provider", "account", "bucket"}`: rows, or whole accounts without `bucket`, that are the same pool and are not drawn |
| `name` | Optional product-row name from a closed vocabulary (`X Subscription`); absent means `row`'s own SubProvider name |

`provider` is a ToolType ID, `account` the account HMAC exactly as the
same record's `accounts[].account` carries it, and `bucket` a bucket ID
under the bucket-label rule. The object is one decision and is ignored
whole when it is malformed, exceeds a bound, names a `name` outside the
vocabulary, lists `row`'s account among `members`, or names an account
the same record does not carry. The `row` account shows that row alone.
When several devices publish one, a viewer applies them in the
order of the newest account observation in each snapshot, then the latest
`published_at`, then the lower device UUID, and skips a decision that names an account an
earlier one already claimed, or whose `row` it does not hold. It is
applied after duplicate accounts fold, resolving references through the folded account IDs.

The HMAC key is the generation-1 quota scalar. The message uses v2
length-prefixed fields: `vibebar/v2/quota-account`, provider ID and one of
(`provider-id`, provider's account identifier), (`email`, trimmed and
lowercased mailbox), or (`device-local`, device UUID, local account ID).
Generation 1 keeps correlation stable across a key rotation. Devices that
lack a portable identity do not merge their accounts. A mailbox obtained
from a quota reading belongs to that reading alone. It is recovered after
restart only when the cache agrees with the bound reading ID in
`quota_account_readings.json` and that file agrees with the subject ID in
the credential vault. The vault holds the mailbox, version and subject ID.
A workspace member with quota sync enabled persists sampling state before
recording new samples. A vault write failure closes the interval and keeps
local sampling after the state write succeeds. Mixed-source readings use a
device-local key unless the login already supplies a provider account ID. A reading without a trusted mailbox or portable login identity
is device-local. Neither the input identity nor provider credentials are sent. Labels with email addresses,
UUIDs or recognizable credentials are dropped. Provider extras and error
strings stay local. Plaintext is capped at 400 KiB.

The newest fetch time wins within a matching provider and account. The
lexically lower device UUID breaks ties at wire-second resolution. A
new fetch time is a change even if the percentages are unchanged.
Ordinary updates wait at least 60 seconds since publication. A tag change
replaces the old entry and adds the new one together. A confirmed switch
between portable tags and an ordinary account removal bypass the wait.
Disabling quota publishing deletes its record.

## `quota-forecast`

Kind `quota_forecast_lane`. Each writer owns at most 256 live records.
The identifier is the unpadded base64url SHA-256 of the v2 length-prefixed
provider, quota account HMAC and bucket ID. The separate collection allows
older clients to keep reading the single-record `quota` collection.
It uses the existing quota scope for publication, reads, status and removal.
Accounts without a portable provider ID or email do not publish lanes.
When a reading's mailbox supplies the tag and differs from the login
mailbox (or no login mailbox exists), local evidence used for publication
and merging is scoped to consecutive readings with that mailbox.
Only observations inside a trusted sampling interval participate. A cycle's
first and last observations and its closing refill must lie in one interval. A mailbox-free
reading closes the interval. Switching mailboxes discards the prior
intervals and withdraws the old lane from this writer. On upgrade, the
first binding can retain earlier evidence if an acknowledged local writer
lane already used that provider and tag. A read recorded while quota sync
was off breaks this continuity. A failed lookup leaves the decision pending.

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

The lane codec and the estimator live in `VibeBarSyncKit`, so a viewer runs
the same code: `SyncViewer.quotaForecast(account:bucket:)` merges every
non-revoked device's lane for the selected account and bucket, models the
bucket as a Mac does with no reading of its own, and evaluates at the
snapshot's fetch time in UTC. A viewer indexes no request detail, so it
passes no activity profile unless the caller supplies one; the result then
equals a Mac's with usage sync off.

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

Pre-push reads candidate pages from the existing session index and does
not start an index refresh. A finished pass does no session work until the
index generation or sharing rules change. An in-progress pass yields
between preparations, checks cancellation, and prepares up to eight
candidates in a tick. It compares up to 500 summary rows per tick with
per-session file identity, nanosecond modification time and size. Indexed
summary information is a fallback for sources without a regular file.
Decoded Codex prefixes are bounded even when their zstd input is small.

The process remembers up to 32,768 checks and their content digests,
including excerpts that were too large to publish. The writer store
already holds published excerpts. Only six recently prepared excerpts are
kept in memory for retries or a subsequent request. An explicit request
can recompute an excerpt evicted from both stores. Turning off sharing
clears the process cache. Writer restoration and peer indexing stream
one body at a time.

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
Queuing a request and applying a verified feed revision for either
`request` or `transcript` wake the local transcript sync loop. The loop
handles requests before background maintenance and speculative prepush.
The periodic pass covers retries, expiry and local index changes.

## `usage`

A full device publishes two forms of evidence. `usage_cost_day` records
come from the same local snapshots that drive the unsynced cost overview.
These snapshots include the max-merged and corrected `cost_history.json`
days and the Cursor account dashboard. Request ledger estimates and
folded rollups do not replace that history.

| Field | Shape |
| --- | --- |
| `id` | `cost/<tool>/<YYYY-MM-DD>`, with an optional opaque account suffix |
| `day` | Publisher's original civil-date label |
| `tool` | Stable cost tool name |
| `tokens`, `micros` | Nonnegative total tokens and integer USD micros |
| `early` | Day lies before the publisher's current 30 civil-day window, including today |
| `models` | Up to 20 rows of model, tokens and USD micros, when available |
| `account` | Opaque Cursor account fingerprint, or null for account-aggregate history |

Keep day totals for the publisher's selected cost history retention.
The `coverage/cost` marker becomes visible with the completed head.
During upgrade the writer tombstones `usage_legacy` and backfills
the new day records before publishing that marker. Once the new path
is ready, readers take only authoritative day records for cost totals.
A peer without the new marker can still supply request evidence.
The device history preference omits that owner's days marked early.
It leaves request lists and the owner's local data available.

Request records use the protocol's `usage_hour` IDs and keep detail for
up to 400 days. They carry `source_day`, the writer's priced amount
(`cost` for a reported amount, otherwise `est.micros` and pricing revision),
and optional `basis`, the original archived amount before repricing.
Readers rank native IDs by protocol source rank, parser version, device
ID, record ID and position. A duplicate removes the losing owner's
tokens and its own accounted amount from that owner's day and tool.
Use the original basis for a repriced archive. Missing prices subtract
zero in cost. Deductions are capped by the day total. A copied log with
no portable ID does not prove a duplicate. The `coverage/usage` marker
continues to select the common request projection.

Cursor's account dashboard also carries Grok Bot charges. Its live
session subject supplies a one-way account fingerprint, so distinct
identified accounts add and a shared account counts once per day. For
copies, select the entire day row by maximum cost, then tokens, then
stable device order. A cached account-aggregate day with no identifiers
competes as a whole with the sum of known accounts for that day. This
conservative fallback avoids stacking a second copy when coverage
overlaps. Historical snapshots cannot identify disjoint accounts.

The overview's dollar totals, device cards, Usage and MCP cost readers
use the adjusted daily dollar projection. The request ledger separately
publishes `usage_token_day` at `tokens/<tool>/<YYYY-MM-DD>`. Its
`tokens` and `early` fields are independent of the cost snapshot.
The source is the same detail plus folded rollups as the standalone
`tokenHeadlineTotals`. Readers subtract only confirmed native
duplicate tokens from the losing device's original tool and day. The
group's overview token peak is the maximum of the adjusted daily sums.
The Cursor day-account selection applies to cost snapshots. The
ledger token projection does not infer request duplicates from an
account identifier.

The `coverage/tokens` marker makes the completed token backfill
visible atomically. Existing cost day IDs stay unchanged during upgrade.
Mixed groups retain their previous aggregate token view until the
selected cost publishers have token coverage. The history switch
applies to both sets of days.

Day totals retain the publisher's date label. A range spanning part
of a date can return that whole day. Request lists and activity slots
use individual timestamps in the viewer's time zone. Shared Usage
and MCP `usage.summary` use final ledger daily token totals with cost
totals. Request counts and request-only dimensions come from detail.
Day-only tokens are unattributed when a request split is unavailable.
Model-filtered aggregates use retained, potentially partial model
evidence. MCP cost snapshots and cost history keep their snapshot fields.

This Mac and the standalone overview use the same cost snapshots,
ledger token headlines and configured legacy Probe inputs. The
standalone peak keeps the greater of the ledger and snapshot token
peaks. Local Usage and MCP `usage.summary` read the request ledger.
Local MCP `cost.snapshot` reads the pre-device-sync cost snapshots,
and `cost.history` reads local cost history. The mini window, menu bar
and reset forecast surface use the pre-device-sync cost evidence.
E-ink usage remains local.

## Range status and aggregation

The presentation exposes enabled ranges and their last verified receipt,
last acknowledged publication, record count and bytes, pending work,
schedule and typed error. New ranges can be identified by strings through
`DeviceSyncRange` and registered with their own service. All preferences
live inside the existing `deviceSync` top-level settings object under the
shared settings writer contract.

The usage index advances by verified head and caches derived cost snapshots
by projection revision and viewer day. The shared Overview and MCP cost
readers use those snapshots, including their day series and independent
token and cost peaks. Usage summaries and per-device cards read the
same final daily totals. Separate request evidence supplies the detail
and duplicate deductions. Projection work runs outside the main
actor. Feed verification decodes staged records in bounded batches
inside the existing atomic transaction. The publication hour journal is
connection-local and a restart rebuilds it.

The publication journal holds the plan being sent. Preparing the next plan
first deletes the targets, headers, fingerprints and receipts of finished
ones, up to eight at a time, in a transaction of its own. A finished plan keeps its terminal row, and the
plan behind the accepted summary keeps its header and fingerprints.

### Unified usage reader (internal loopback gate)

Before first adoption, existing totals remain authoritative. After verified
adoption, the Mac reads group and device days independently. Usage and MCP
use ledger tokens for each day, falling back to the cost tokens only when
that field is null. Request counts still come from detail. A closed sharing
grant hides the affected device and group until a replacement publication.
Custom sets require a local projection. Local-only queries retain the local
ledger. See [the client checklist](usage-summary-handoff.md).
