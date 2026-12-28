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
