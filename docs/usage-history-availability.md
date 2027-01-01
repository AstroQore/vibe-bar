# Reading unified cost history

The optional `issue` field in `cost.history` applies to the requested
tools, devices and interval. When absent, the usual `days` response applies,
including zero-valued rows and empty history. When present, the interval is
incomplete and its empty array cannot be interpreted as zero spend.

| Value | Meaning |
| --- | --- |
| `reading` | Just after launch: the group's last totals are still being read. Only the app's own cards show it; an MCP read for the group is refused with a request to retry. |
| `waiting_for_republication` | A withdrawal or missing evidence requires a new publication. |
| `expired` | Retained contenders cannot reconstruct the selection. |
| `unrecoverable` | The interval touches the loss boundary or recovery is required. |
| `unavailable` | The generation changed or the projection could not be read. |

A provider card requires that provider's full history. A combined card
requires every visible member. The overview preserves readable recent
periods past the recovery boundary and the explicit local picker stays local.

## Calendar

Follow the design's day record contract. Full Macs keep the reporting Mac's
civil label. A writer or legacy subject uses its fixed accounting zone.
The viewer matches these labels against today and yesterday on its local
Gregorian calendar. A row has no time-of-day evidence to split or shift.
A label ahead of the viewer becomes visible at the viewer's midnight.
A local day ends at the next calendar midnight, including across DST.

## Proposed localized labels

The app uses existing localized status labels until these keys ship in the
shared strings package. Each applies to provider details, provider overview
cards and the combined history or summary card.

| Key | English | 简体中文 |
| --- | --- | --- |
| `cost.history.waitingForRepublication` | Waiting for updated usage | 等待重新发布用量 |
| `cost.history.expired` | Usage history has expired | 用量历史已过期 |
| `cost.history.unrecoverable` | Usage history can’t be recovered | 无法恢复用量历史 |
