# Unified usage handoff for Mac and companion clients

The release gate stays closed. Use the `settings.deviceSync.unified.*`
keys from `vibe-bar-i18n` 0.47.0.
Use named placeholders with the catalog's formatter. Only full Macs can
change authority. Only the statistics Mac can resolve writer links.

- Show generation time, sync progress, source health and coverage separately.
  Use unknown ranges even when no day row exists. Never turn unavailable,
  suppressed or expired ranges into zero. Show the loss boundary and sources
  before recovery. Routine price updates are automatic. At takeover, renew
  a preview older than one hour. Show totals alone for partial days, and
  disclose daily changes even when the overall amount stays the same.
- Combine a bound writer and its legacy subject on one card. Display H and
  the writer before confirmation. Explain conflicts and recovery on the
  statistics Mac. A history withdrawal leaves the writer's v2 data intact.
- iPhone should pin the new kit, switch MobileSyncModel on first adoption,
  use independent UsageReport device figures and redact names in widgets.
- Probe tests should accept the extra collection in a roster while sealing
  only to granted collections. Keep the existing v1 upload path.
- Before release, repeat the synthetic size test with authorized real data
  and record daily growth, peak backfill, changes and tombstones, two live
  terms, viewer traffic, cold phone time, disk and peak memory. Check a
  1.12.x Mac, iPhone a9feea36, both new clients and a live v1 Linux host.

### Reading pending withdrawals

Use `DeviceSyncCostOverview.groupWaitingForRepublication` to show
`sync.usage.republish` in place of the group number. Apply the same rule to
cards whose roster ID or subject is in `waitingForRepublication`. Other
cards remain readable. A zero amount with no pending flag is a real zero.
The ledger rejects affected queries with `usage_waiting_for_republication`.
The published total replaces the probe-inclusive local calculation. Probes
remain part of the standalone view.

To profile custom selections, run
`VIBEBAR_LARGE_SELECTION=1 swift test --filter testCustomSelectionHistoryBenchmark`
in a fresh process. The test reports Darwin process peak RSS in bytes
before input construction, after construction and after projection. Its
elapsed interval covers projection only. Both synthetic writers report
the same request IDs to exercise winner selection.
