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

Two writers supply 730 days of 1,000 events each with matching IDs.
Darwin reports process high-water RSS in bytes. Measure the increase over
the loaded synthetic input, with targets of 200 MB, 5 seconds cold and
300 ms for a recent edit. Default measures adoption of published days.
Custom measures the array-backed election and a known independent last-day
replacement. These timings exclude SQLite decoding, relay and publication.
