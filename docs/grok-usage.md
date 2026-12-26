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

## Backfill this Mac from Cursor

Enable SpaceXSI and agent refresh tools, leave Cost Privacy Mode off and
use the local MCP server. Request `status.get` with
`{"cursorHistoryBackfill":true}`. macOS may ask for Cursor Safe Storage
access. The ordinary seven-day diagnostic remains read-only. The import
reads the signed-in Cursor app's personal billing items. It adds usage
to Grok Build in the local ledger. With device sync enabled, choose this
Mac to inspect the imported history.

Check `cursorAccountEvents.state` and `importedEvents`. A successful
call can add zero rows when the window is empty, already present or
covered locally. Repeat at least 20 seconds apart to reach older dates.
Each call extends history by up to 30 days within cost retention, with
a shared budget of 20 pages and 90 seconds. After `truncated`, repeat
to retry with a smaller window. Only complete windows advance progress.
Clearing cost data also clears the import and its progress.

Cursor, Grok Bot and Grok Chat contribute token meters. Grants, unknown
products, missing IDs and inconsistent totals are skipped. Contracted
prices do not change the cost card. Cursor billing IDs do not identify
desktop generations. To avoid adding the same turn twice, the import
skips the Cursor product on local Grok usage days and on adjacent days
around desktop stops. Bot and Chat still count. A legacy Cursor account
day takes precedence over all three products. This can undercount other
requests on covered days. The same rules apply when local data arrives later. The import is excluded from device sync because another Mac may
already have the corresponding local turns.
