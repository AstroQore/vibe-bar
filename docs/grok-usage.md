# Grok and Cursor history

Vibe Bar reads Grok Build turn totals and the Cursor usage feed. To include
hosted products, export a daily chart grouped by product from
[Grok Usage](https://grok.com/dashboard/usage). Use the chart CSV with
`period_start,period_end,product,usd,tokens`. The detailed billing export
can include personal data and is not accepted.

From a source checkout, run the following command with your file names.

```sh
python3 Scripts/import_grok_usage.py --workspace personal chart-1.csv chart-2.csv
```

Use the same non-secret label for the same workspace everywhere. Prefer
importing on one Mac and letting Device Sync distribute the daily totals.
Newer files listed last replace overlapping days for that product. Refresh
costs after importing. The import stays under `~/.vibebar/grok_usage` as
a source file. Move it out to stop reading it and refresh again. Use
`--directory` to prepare an offline copy.

Each daily chart label is compared with the corresponding calendar day
across devices. Only the token shortfall is added. Where request timestamps survive, overlap is
computed in UTC while the original local day stays visible. Older daily-only
totals retain their calendar labels and may differ around midnight. A daily
aggregate cannot identify individual requests, separate workspaces in
local logs, or reconstruct hourly and project breakdowns. The app retains
reported extra charges separately in the import. Subscription coverage
and charges are not added to estimated API cost. All syncing Macs should
use a build that understands these imports.
