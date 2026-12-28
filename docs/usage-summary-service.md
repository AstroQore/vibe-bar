# Shared totals service for the Mac

Use `DeviceSyncModel.usageSummary` for commands and
`DeviceSyncPresentation.sharedUsage` for display. The production policy
is `UsageSummaryAvailability.production`. Hide the entry when
`sharedUsage.available` is false. The default policy constructs no service,
starts no observation task and does not read or write the opt-in metadata.
Only tests inject the alternative policy.

The actor exposes `state` and `updates()` (newest value, initial value
included). The app bridge assigns the presentation only on change.
No getter scans the store or opens a connection.

| Command | Meaning |
| --- | --- |
| `enable()` | Requires usage sync. Opt in on this full Mac. Follow an existing authority, or prepare an initial claim after draining evidence. |
| `disable()` | Cancel local work and detach the adopted view. Keep the group claim, history and other readers intact. |
| `takeOver()` | Explicitly request the next term. |
| `recount()` | Explicit calculation or recovery using current evidence. |
| `confirm(_:)` | Submit the identifier returned by the immediately preceding confirmation prompt. |
| `cancelConfirmation(_:)` | Abandon that preview. A restart also abandons an unsigned prompt. |
| `retry()` | Retry the current storage stop or failed read. |
| `setSharing(workspace:producer:name:timeZone:enabled:)` | Grant, withdraw or regrant after explicit consent. The two UUIDs are the Linux source workspace and producer. |
| `answer(_:sameMachine:)` | Pass the question from the state unchanged. Only the current projector can answer. |

All result-bearing commands are asynchronous and return `SharedUsageResult`.
Only `busy` means the service did not accept the command. Wait for the
current operation to finish before offering another attempt. For
`catchingUp`, observe updates instead of submitting the command again.

## Trial and rollback

Once **any Mac** has tried shared totals, every rollback build must contain
**#630**. Earlier builds cannot safely retire in-flight history batches.
Pass the same availability to the engine and service before engine startup.
Outbox settlement precedes the first host refresh. Supply the live usage-sync
preference to the engine at construction. It gates restore and replay
independently of the saved summary choice. Consent withdrawal remains
available. Pausing preserves the last acknowledged ledger revision,
while clearing the usage collection invalidates it.

## Local choice and automatic reading

`preference` is one of `automatic`, `on` and `off`. The existing
membership-specific `usage_enabled` metadata keeps true and false intact.
A separate `usage_local_off` bit survives leave and rejoin. Leaving migrates
a legacy false bit before clearing membership state. Explicit enable clears
the local veto and applies only to the current membership. A failed disable
write still stops this session and reports failure. Retry before restarting.
A missing key means automatic. An old installation that erased its key
on disable left no evidence distinguishing that choice from first use.
Reading the choice does not write a migration record.

* `enabled` describes the effective shared view. `following` identifies
  an automatic reader. It requires usage sync and a current active peer
  authority. It cannot register the collection, sign a claim, publish
  totals or forward Linux history. Explicitly enable before taking over.
* `publisher` and `publisherName` identify the group authority even
  when this Mac has opted out. Use the identifier if no name is known.
  Removal ends automatic reading and returns to local calculation.
  Route the automatic reader’s `enable` notice action to explicit opt-in.
  A Mac that explicitly opted out gets no prompt on removal. Only an opted-in
  member gets a takeover action. Retry on a follower pulls fresh evidence
  and repeats the read without changing consent. Manual refresh and MCP
  demand use read permission independently of write permission.
* Badge `asleep` reflects the existing sleeping device state. `offline`
  reflects stale or unreachable peers. A sleeping marker can outlast
  the freshness window, so avoid implying a specific elapsed time.
* `history[subject]` distinguishes `importing`, `missing` and `unverified`.
  The last value includes unknown coverage and failed verification.
  `incomplete` remains available as the union.
* Question `kind` distinguishes `waiting`, `conflict` and `confirmAgain`.
  Use `canAnswerSame` and `canAnswerDifferent` to present only legal choices.
  Conflicting decision tips are resolved using the corresponding
  `keepIfSame` or `keepIfDifferent` digest. Reconfirmation attests the
  existing binding. A negative answer cannot revoke a pinned binding.
  Offer confirmation or defer it. Reopening a paused grant requires a
  verified withdrawal. Otherwise surface `usage_sharing_paused`.

Currency is signed micro-USD. Dates named `from` in a price report and
`through` in recovery are calendar labels. The question's `from` is a
Unix second. The manifest's `generatedAt` is a Unix second converted to
a Foundation Date on the presentation. Keep stale totals visible with
their original generation date. Missing price attribution is unknown.
For an explicit takeover with incomplete usage, `waitingForPriceInput`
identifies the first missing device. Show the available totals with
`Price.partial` and a nil price effect. The user may wait or confirm the
preview. A conflicting input or a missing required checkpoint still
blocks takeover. An input change invalidates the pending approval.
A price approval may return a second, separate loss confirmation.
Do not reuse a confirmation after its evidence has changed.

Conflicting restart roots and missing proof with neither a restart nor
a takeover plan offer `useLocal`. Invoke `disable()` to recover local
statistics. Preserve evidence for a later sync or a peer with a verified
copy. The command cannot repair a contradictory signed history.

## Which figures are in use

Read `basis` (shared or local), `asOf` and `fallbackReason` together.
Local means the ordinary synchronized-device calculation, including the
existing filters. The local date is the evaluation time, not a peer
watermark. `generatedAt` remains the accepted manifest time. `following`
describes the automatic relationship even while using local numbers.

Compare this Mac’s acknowledged usage head and hash with its manifest
input. A changed ledger revision or a deferred hour also counts until
published. After restart, a nonempty ledger needs a successful publication
before its process-local revision can be trusted. An idle manifest has no expiry. The existing publication
cooldown caps at 600 seconds. Allow one full coalescing window and one
retry window (1,200 seconds total). Continuous lag starts at the first
observation and further writes do not restart it. Mark lagging readers
as catching up immediately. Explicit opt-in keeps the shared view.

Automatic readers fall back on `newerUsage` after that grace period.
`missingEvidence` and `recoveryRequired` bypass the grace period. Require
60 seconds of observed catch-up (one regular host refresh interval)
before switching back. A fresh gap resets that stability interval.
Heartbeat presence cannot prove that the other Mac still runs a publisher.
No existing wire field advertises that preference or build policy.

MCP cost and usage aggregate tools report `basis` while the service is
available. Request lists report `detail` because they read individual
requests. During a switch, reject mixed-source results and retry the
query after the host has applied the new view.

## Invariants

* A routine price update on the same term uses the current resolved price
  table. Existing final records go through the original freeze rules.
  On takeover compare the open-day results and any known price-only
  effect. A nonzero effect on any day requires confirmation even when totals agree.
  If the previous table is unavailable, differing totals require a
  result-only prompt. The claim still checks its input mark, local
  evidence and price generation before signing.
* The importer for an existing subject comes from the pinned chain.
  With competing new roots, the smallest owner and digest win. Readers
  surface that importer. The forwarder processes its own selected roots
  only. A losing proposal cannot replace the selected importer.
* The scheduler coalesces signals, spaces updates by the existing
  19-times-duration rest rule and resumes refused storage work with a
  30, 60, 120, 240, 480 second budget. New evidence can reopen an
  exhausted budget after cooldown. Manual retry is separate.
* An unavailable release preserves the local preference, closes interrupted
  staging with deletions only and keeps consent withdrawal available.
  The sync store retains retired head hashes with record identifiers and
  a repair descriptor until the writer advances. If a matching retired
  envelope arrives late, the verified feed restores its records. Other
  signed conflicts still stop the writer. Suspension gives network
  withdrawal 250 ms to finish before leaving it to the serialized tail.
* The scope is local to the workspace and device. A pending signed
  envelope must settle against the verified head. Cancellation cannot
  undo bytes already accepted by the relay. Do not delete the journal
  or assume a lost response means refusal.
