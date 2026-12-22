# Cross-client contracts

Vibe Bar ships as two clients — this macOS app and Vibe Bar Desktop —
and these files are what keep them one product rather than two that
resemble each other. Each is generated from this repository, because
this app is the reference implementation, and each is checked here so a
change fails in the repository that caused it.

Vibe Bar Desktop vendors its own copy of each file and checks it against
its own implementation. That copy is updated by hand, so a change here
is not finished until it has been carried across.

| File | Covers | Checked by |
| --- | --- | --- |
| `design-tokens-v1.json` | Provider accents, quota-bar colours and thresholds, card recipe | `DesignTokenContractTests` |
| `provider-catalog-v1.json` | Companies, products, SubProviders, harnesses, price families, shared-pool definitions, brand marks and mark-file digests | `ProviderCatalogContractTests` |
| `quota-naming-v1.json` | The quota axis: L1 company, L2 SubProvider, L3 group, and the rules that assign them | `QuotaNamingContractTests` |
| `forecast-v1.json` | The quota pace forecast, as evaluated vectors | `ForecastContractTests` |
| `settings-write-v1.md` | How either client may write `settings.json` without losing the other's data | `SettingsDocumentTests`, `SettingsStoreMergeTests` |
| `settings-value-equality-v1.json` | When two JSON values mean the same setting, and the one place the clients disagree | `SettingsValueEqualityContractTests` |
| `settings-merge-v1.json` | The three-way patch, which only this client performs | `SettingsMergeContractTests` |

## `design-tokens-v1.json`

Generated from `Theme.swift`. A provider that is teal in one client and
green in the other is two providers as far as the reader is concerned,
so the test binds every value back to its declaration in the theme.

## `provider-catalog-v1.json`

Serialised from the typed `ProviderCatalog` (VibeBarSyncKit) by
`ProviderCatalogDocument`, together with the human-readable
`docs/provider-catalog.md`; nothing parses Swift source. The file
carries `schema` and `schemaVersion`, has no timestamps, and lists
everything in catalogue order, so the same catalogue always renders
the same bytes. The test regenerates both and diffs; to write them:

```sh
VIBEBAR_WRITE_PROVIDER_CATALOG=1 swift test --filter ProviderCatalogContractTests
python3 Scripts/generate_quota_naming_contract.py
```

Regenerate after any change to the catalogue and after any change to a
file under `Resources/ProviderIcons` — the contract carries every mark
file's digest.

A SubProvider (quota axis) and a harness (usage axis) are separate
arrays. A harness's `companyID` is the company Vibe Bar files it under
for display — the same meaning a company has everywhere, not a claim
about who made it. Its `ledgerClassification` holds the ledger `tool`
its rows are stored under, the `subProviderID` that tool is filed under
(absent exactly for `noQuotaHarness`) and `defaultForTool` — a storage
classification, not a billing claim. A company's `quotaPlacement`
(`dedicated` / `misc` / `none`) and `quotaRepresentativeTool` describe
this reference client's layout, not an obligation on another client. A
quota source's `grouping` is `byNamingRules` (each bucket goes through
`quota-naming-v1.json`'s L3 rules, which may give it no group) or
`ungrouped`. A price family's `noQuotaModelIDPrefixes` and
`noQuotaProviderAliases` say only which table a no-quota harness's
model label is tried against — not that the model has a price there,
not who built it, and not the full pricing algorithm. Only confirmed
facts appear; an absent optional field means the catalogue states none,
and the Markdown says whether that is unknown, not applicable or
conflicting. Ids follow the stability rules in
`CatalogIdentifiers.swift`: existing `ToolType`, bucket, harness and
price-family identifiers verbatim; every new one lowercase with
hyphens, naming the thing rather than a hierarchy that could move (a
company's name may be part of a product's recognisable name, as in
`github-copilot`), never renamed or reused — a later arrival
disambiguates itself. A mark's id is the id of the entity it stands
for: a company's mark the `CompanyID`, a product's or SubProvider's the
`ProductID` or `SubProviderID`, a harness-only mark the `HarnessID`, a
pool's the `PoolID` — never an asset file's or adapter's name or a
company-product compound; one id however many entities wear it; and
where a company and its only SubProvider would both claim a mark, it
belongs to the one the artwork depicts (`ProviderCatalogTests` pins
which). Marks are named, not drawn: `resourceName` is the
asset name without extension, `markAssets` holds each file's SHA-256
under `Resources/ProviderIcons` (so the test also fails when an SVG
changes without a regeneration), and Apple-only drawing details stay
out. `quota-naming-v1.json` takes its L1 / L2 names and its bucket
overrides from this file, so regenerate this one first.

**Evolution.** `schemaVersion` versions the structure, not the data:

- Adding an entity (a company, a harness, a mark …) or a confirmed
  relation is a data change and leaves `schemaVersion` alone.
- Adding an optional field or a new entity kind is a structural minor
  change (`1.1.0`).
- Removing a field, changing a field's meaning or reusing an id is
  breaking and needs a new schema (`provider-catalog-v2`).

Consumers must ignore optional fields they do not know and keep, or
safely skip, ids they do not know. A consumer identifies the data it
built against by the contract file's SHA-256 or the source revision it
was generated from; there is deliberately no hand-maintained revision
counter.

## `quota-naming-v1.json`

Generated by `Scripts/generate_quota_naming_contract.py` from
`provider-catalog-v1.json` (L1 / L2 and the overrides, read and
validated as JSON), `MenuBarQuotaGrouping.swift`,
`MiniWindowGroupLabelCatalog.swift` and `QuotaFieldRegistry.swift`. The
main test re-runs the generator and diffs, so it covers rules added
after the test was written.

Note what the tables alone cannot tell a second implementation, and why
`groupKeyOrder` and `branchStyle` are in the file: whether a bucket is
an L3 group of its own at all, and in what order the rules apply.

## `forecast-v1.json`

Each case is evaluated at 25%, 50%, 75% and 95% of its window, and both
clients must agree on every field — verdicts and confidences exactly,
numbers to 1e-6. A gap smaller than a reader could see still means the
two implementations have started to diverge.

Cases whose input carries `completedCycles` exercise the historical
projection, which the first five leave untouched. They also encode two
decisions that were got wrong once: a cycle's stored `windowStart` is
used as it stands rather than reconstructed from the nominal window
(many buckets refill far more often than the window they advertise, so a
short span is usually the truth), and the observation stamped at a
cycle's end belongs to the cycle that follows.

A bucket with `notStarted: true` (Claude's and Codex's 5-hour and weekly
windows before the account's first request) has **no** forecast and no
pace, whatever reset it carries: Codex quotes "a whole window from now" for
such a window and that reset slides with every read. No vector carries the
flag, so the cases above are unchanged; a second implementation must apply
the same guard before evaluating any of them. The cached bucket writes the
key only when it is true.

Regenerate the cycle-carrying cases with:

```sh
VIBEBAR_EMIT_FORECAST_VECTORS=/tmp/cycles.json swift test --filter ForecastVectorGenerator
```

## `settings-write-v1.md`, `settings-value-equality-v1.json`, `settings-merge-v1.json`

The write rule is prose because what has to match is a procedure, not a
table. Underneath it, the two files split by who implements what.

Value equality is the shared part: both clients decide whether a value
changed, and a disagreement is not academic — whichever side thinks it
did writes a file the other did not expect, and tells its user a setting
was replaced when nothing happened to it. Numbers are why it is not
structural equality, and the file records the one case where the two
clients genuinely differ rather than papering over it. Each side asserts
that its own recorded behaviour is still true, so the note explaining why
it was left alone cannot go stale unnoticed.

The merge vectors are this client's alone. Vibe Bar Desktop holds no
in-memory settings model — every surface reads the file when it needs it
— so its writes are a locked read, the changed keys set on top, and a
write. There is no second state to reconcile there, and a merge it never
calls would be worse than none.

### Settings keys added without a contract change

`quotaAlerts` (an object: `enabled`, `usageThresholdsEnabled`,
`usageThresholds`, `unusedBeforeResetEnabled`, `unusedBeforeResetLeadHours`,
`unusedBeforeResetMinimumRemainingPercent`, `resetCreditExpiryEnabled`,
`resetCreditExpiryLeadHours`, `lowBalanceEnabled`, `lowBalanceThresholdUSD`,
`mutedTools`) is an ordinary top-level key: a client that does not know it
keeps it on write, as the first merge case requires. Nothing it holds changes
as the app runs — the record of sent alerts is `quota_alert_state.json`,
which only this client reads.
