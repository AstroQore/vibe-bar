# Reading a unified usage selection

The gate stays off. With the gate on, the default view consumes the
accepted daily summary. Its selection descriptor holds controls and daily
baselines. It keeps neither an open read transaction nor the hourly events.
A cache miss reopens the pinned generation and verifies the manifest, usage
and summary controls, local index generations and device evidence. A device
heartbeat does not change the evidence. Advancing the retention watermark
alone does not delete facts. Actual pruning changes the index generation.

## Election and reuse

The engine, cost reader and Usage ledger share one projection lane. A query
pins its derived rows before starting ledger statements. A cancelled scan
discards its unfinished accumulators. A changed attachment invalidates a
suspended query.

The portable request ID is the partition key. SQLite orders indexed IDs
across owners and dates, finishing the last ID of each batch before yielding
it. Anonymous requests count independently. Array fixtures put offsets in
hash buckets and compare the original IDs within a bucket. The cost and
ledger elections retain their distinct eligibility rules. Deductions per
losing owner and model are added before clamping the daily baselines. Cloud
account adjustments run after all batches. Thus no two batches can elect
the same ID, even if contenders disagree on day, tool or writer.

For independent UTC writers the cache holds one scope of day rows before
retention. The existing dirty slots cover deleted and inserted rows and
surviving competitors for every dirty ID. A gated transaction records the
old and new generation and earliest dirty slot. Only a direct successor
with unchanged scope and pricing may reuse earlier days. The reader checks
for any ID on both sides of the UTC cut, including unchanged IDs. A crossing
or insufficient evidence falls back to a global scan. The same applies to
mixed baselines, legacy feeds, handoffs and changed accounting zones.
Retention runs on the assembled days.

The fast path is process-local. Reopening the app loses derived rows.
Legacy coverage verification still materializes its own facts during a
query. Peak batch size depends on the largest ID group.

## Measurement

Run in a fresh test process on macOS:

```sh
swift build -c release --target VibeBarCore -Xswiftc -enable-testing
bash Scripts/benchmark_usage_selection.sh
```

The default matrix runs 400 and 730 days. Each full Mac and the writer
contributes 1,000 events a day. All three share portable IDs. Daily Mac
baselines cover four tools. The update adds one unique writer event on the
last day. The test verifies retained tokens and the number of day labels.

| Scenario | Timed work |
| --- | --- |
| array | Mixed election with preloaded arrays |
| sqlite | Open the synthetic store, load daily baselines, decode the event stream and elect the mixed result |
| early | SQLite path plus removal of the first half of Mac A's baselines and recalculation of its device card |
| legacy | SQLite path plus 1,000 imported facts per day, coverage verification and aggregation |

SQLite seeding runs in a separate process. Each case removes its temporary
store before the next case. Time starts after fixture preparation. The
SQLite update includes the insert and opens a new read transaction. No
network, relay, roster exchange or summary publication occurs. The
730-day case deliberately keeps more events than production retention.
Darwin high-water RSS in bytes is relative to the pre-computation mark.
Report the larger of the two increases. Targets are 200 MB, 5 seconds cold
and 300 ms for the update. Use `DAYS=2` for a smoke test or
`WRITERS_ONLY=1` to run the original two-writer benchmark.

## Reader coordination

Each adoption keeps up to four successful scopes in recency order. Hits
read under a short lock without entering the projection actor. A head
change or an index behind the visible stream allows three retries after
25, 75 and 150 ms. Each retry reads the latest attachment. Persistent
failure is surfaced to the dashboard or cost history. Failed reads do
not populate the dashboard facts cache.

Closing a read connection retires its handle. An active statement holds
its own reference until it unwinds. Scans check closure and disablement
every 128 rows and around each batch. The close-call test sets a 150 ms
limit while a simulated election holds a batch for 350 ms. Run with
`VIBEBAR_LARGE_CLOSE=1` to use 400,000 indexed rows.

## Background selections and shared scans

The 400-day release gate is 200 MB additional high-water RSS and five
seconds cold. Report 730 days as stress coverage. The original 300 ms
single-update target was retired by the dispatcher. A compatible previous
result stays visible with an updating indicator during background work.

Use a monotonic deadline after completion. Wait 19 times the measured
duration, clamped to 1–600 seconds. This targets 5% duty for repeated work
between the clamps. A user refresh can bypass the wait. A scope that has
no reader does not start a new scan. A new descriptor can inherit the
last successful rows and their deadline only while the roster, visibility,
grants, writer attribution, pricing and effective time boundaries permit
it. Never retain the previous descriptor through a chain of generations.

The aggregate and early-history cards each maintain their own elections.
All receive the same complete portable-ID batches. A sole full Mac cannot
lose a request to another owner. Its Grok rows still require the UTC
coverage election. The original full projection is the differential oracle.

The selection reader folds legacy rows in lid order inside one pinned
SQLite snapshot. Counts, digest, strict ordering and tool payloads must
validate before publishing. The current feed is checked while provisional
totals are being built. Trusted fallback is verified by the paged reader.
The per-request fingerprint dictionary remains a publisher concern.
Custom selections fold day and UTC totals, model amounts and partial-day
membership. Model keys are UTF-8 bytes. Flush at 4,096 keys or 2 MB of key
bytes, use temporary files with binary merge levels, then rank only complete
model totals including non-legacy providers. Cancellation drops provisional
results and releases the files. There are no new SQLite tables.

Run the eight cases and the sustained-demand simulation with:

```sh
swift build -c release --target VibeBarCore -Xswiftc -enable-testing
RUN_HOUR=1 bash Scripts/benchmark_usage_selection.sh
```

For each 400-day case a separate process starts with a cold result at
minute zero. The driver inserts one unique writer event each simulated
minute for 60 minutes. It checks the production rest policy at each arrival,
using measured wall time and the virtual minute clock. It measures actual
process user plus system CPU for the eligible recalculations only, excluding
the initial build, fixture generation, inserts and idle time. A pending
update after the final arrival is outside the measurement. This is a
minute-sampled simulation, not a wall-clock energy measurement.
