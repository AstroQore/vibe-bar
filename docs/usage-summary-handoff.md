# Unified usage handoff for Mac and companion clients

The release gate stays closed. Proposed keys belong in vibe-bar-i18n.
Use named placeholders with the catalog's formatter. Only full Macs can
change authority. Only the statistics Mac can resolve writer links.

| Key | English | 中文 | Placement |
| --- | --- | --- | --- |
| sync.usage.unified | Unified statistics | 统一统计 | Device sync settings |
| sync.usage.projector | Statistics Mac | 统计 Mac | Settings, overview |
| sync.usage.takeOver | Take over statistics | 接管统计 | Full Mac |
| sync.usage.reprice | Review price changes | 核对价格变化 | Takeover difference report |
| sync.usage.restart | Start statistics again | 重新开始统计 | Recovery confirmation |
| sync.usage.loss | History through {day} cannot be recovered | 截至 {day} 的历史无法恢复 | Recovery confirmation |
| sync.usage.share | Share this machine’s history | 共享这台设备的历史 | Importer, per machine |
| sync.usage.consent | Every group device, including iPhones, can read and store this machine’s name, usage history and model names. Turning sharing off or revoking a device cannot recall copies already saved. | 群组中的所有设备（包括 iPhone）都能读取并保存这台设备的名称、用量历史和模型名称。关闭共享或撤销设备后，已保存的副本仍会保留。 | Before enabling |
| sync.usage.withdraw | Stop sharing history | 停止共享历史 | Full Mac |
| sync.usage.restore | Share history again | 重新共享历史 | Importer |
| sync.usage.confirm | Confirm link | 确认关联 | Writer link |
| sync.usage.reject | Reject link | 拒绝关联 | Writer link |
| sync.usage.resolve | Resolve conflict | 解决冲突 | Writer link |
| sync.usage.reconfirm | Confirm this link again | 重新确认此关联 | Lost decision |
| sync.usage.link | {writer} replaced {device} from {hour} | {writer} 从 {hour} 起接替了 {device} | Link preview |
| sync.usage.beforeLink | Counted before linking | 关联前已计入 | Device card |
| sync.usage.independent | Device totals are calculated independently | 各设备用量独立计算 | Device cards |
| sync.usage.preparing | Preparing shared statistics | 正在准备共享统计 | Overview |
| sync.usage.updated | Updated {time} | 更新于 {time} | Overview |
| sync.usage.updating | Updating statistics | 正在更新统计 | Overview |
| sync.usage.behind | Catching up with device data | 正在追赶设备数据 | Overview |
| sync.usage.stopped | Statistics Mac revoked | 统计 Mac 已被撤销 | Overview |
| sync.usage.stale | Last verified {time} | 上次验证于 {time} | Overview |
| sync.usage.upgrade | Update to read these statistics | 请更新以读取这些统计 | Overview |
| sync.usage.storage | Shared storage is full | 共享存储空间已满 | Projector or importer |
| sync.usage.resume | Resume publishing | 恢复发布 | After storage relief |
| sync.usage.size | This group is too large | 群组规模超出限制 | Projector |
| sync.usage.republish | Waiting for updated sharing settings to take effect | 正在等待新的共享设置生效 | Group and affected card |
| sync.usage.importing | Importing history through {time} | 正在导入截至 {time} 的历史 | Device card |
| sync.usage.partial | History incomplete | 历史不完整 | Gaps, partial ranges |
| sync.usage.unknown | No known usage yet | 暂无已知用量 | Unknown ranges |
| sync.usage.noDetail | Imported history has no request details | 导入的历史没有请求明细 | Request list |
| sync.usage.local | Calculated on this Mac | 在此 Mac 上计算 | Custom selection |
| sync.usage.expired | Request details expired | 请求明细已过期 | Custom final days |
| sync.usage.frozen | Frozen figures exclude a later change | 冻结的数字未计入后续变化 | Regeneration needed |
| sync.usage.unavailable | History sharing was turned off | 历史共享已关闭 | Unavailable days |
| sync.usage.difference | Compare imported and counted usage | 对比导入和计入的用量 | Importer report |

- Show generation time, sync progress, source health and coverage separately.
  Use unknown ranges even when no day row exists. Never turn unavailable,
  suppressed or expired ranges into zero. Show the loss boundary and sources
  before recovery. Require a new price report after a price change.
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
