# ChatGPT allowances in older releases

ChatGPT Chat tracking is retired. The current app shows ChatGPT Agentic
(Codex) quota on the OpenAI page. This page describes the ChatGPT Chat
feature and its setup in older releases.

The ChatGPT card shows feature allowances and Codex limits together on the
Overview. The model view and the OpenAI page still show each named quota
group. Use the card's refresh button to update both sources. Allowances and
history stay with their source accounts; a common plan badge describes the
plan name when both sources agree.

The feature source tracks Image Generation and Deep Research, and — when
asked to — the GPT-6 Pro and
GPT-5.6 Sol Pro message allowances. Enable it in OpenAI settings; a Codex
login is enough, and the existing browser import or built-in login works
too. No browser extension is required.

## Defaults

Both switches — tracking Chat, and counting Pro model messages — are on.
The Chat account appears only when there is a credential it can use: the
Codex OAuth login or a chatgpt.com web session. `ChatGPTChatSettings` carries
a `defaultsVersion`; a settings file written under an older version takes the
current defaults once, and a choice made after that is kept.

## Estimated and confirmed totals

The adapter reads the service remainder and reset time. It tries the Codex
CLI's OAuth bearer first — the credential the Codex quota already reads — and
only then the web cookie and the WebView session, so a Codex login needs no
separate web login for Chat. It reuses the Codex source's `/wham/usage` plan parser
through whichever Chat transport answered. There are no fixed feature totals.

The service never states a total, so two figures stand in for it. From the
first read, the largest remainder ever reported for the account and plan is
the estimate: the allowance is at least that, and on the day it refills it is
exactly that. Every read therefore shows a percentage, marked estimated. The
window is the longest distance seen to the current reset deadline, as the
smallest standard window — a day, a week, 30 days — that holds it: a
deadline is never more than one window away, and remembering the longest
distance keeps a fixed monthly deadline "Monthly" on its last day rather
than shrinking with it. A monthly allowance is a normal row on day one, not
a season of "learning". Three consistent observed reset boundaries with
the same remainder then confirm the total and its window and take the
estimate mark off. Reads must bracket the reported boundary and be close
enough to it to avoid treating a long offline gap as a fresh full allowance;
moving unused reset times do not count, and a measured window snaps to the
standard one it is within minutes of, so a read a little after the boundary
does not confirm "a day and two minutes". A remainder above the confirmed
total raises the estimate and withdraws the confirmation.

While nothing has been spent, the service reports "now + window" as the
reset on every read. Such a row is marked as a rolling reset, so the reset
history does not read each poll gap as an early reset. Once something is
spent the deadline stands still and the cycle is recorded; the read that
finds the allowance refilled closes it. A changed account
or plan starts over; a read that could not name the plan keeps what is known.

Estimated and confirmed rows alike go through the standard quota row,
forecast, pace, history, menu bar and mini-window paths. A row with no
percentage at all draws a still, dashed track.

## Pro model messages

The service reports no count for GPT-6 Pro or GPT-5.6 Sol Pro. Its
`conversation/init` reply names a model only once it is exhausted
(`model_limits`: `model_slug`, `resets_after`, `using_default_model_slug`),
and `/backend-api/models` carries no allowance fields. As of 2026-09-30,
OpenAI's [GPT-5.6 and GPT-6 Pro in ChatGPT](https://help.openai.com/en/articles/20001354)
article describes daily and weekly allowance structures without numeric
totals. [About ChatGPT Pro tiers](https://help.openai.com/en/articles/9793128-about-chatgpt-pro-tiers)
also distinguishes new and grandfathered Pro $200 subscriptions, whose
allowances differ. A plan name alone cannot identify a total, and Vibe Bar
ships no fixed Pro-model caps.

Vibe Bar can read newly verified totals from the public
[AstroQore/vibebar-quota-limits](https://github.com/AstroQore/vibebar-quota-limits)
repository (`limits.json`, described by `schema.json`), so a changed allowance
reaches the app without a release. The table is fetched alongside the pricing
catalogs, on the same interval; the last valid copy is kept in
`~/.vibebar/quota_limits.json` and used offline. A row for an unknown provider
or with a malformed field is skipped, and a document with another
`schemaVersion` is ignored. Each Chat Pro row must carry a valid `verifiedAt`
date of 2026-09-30 or later. Older rows are skipped in both downloads and
caches. A valid document whose rows are all outdated becomes an empty table,
so adopting it cannot restore an earlier total through the last-good fallback.
Freshness cannot establish a subscription cohort. Schema 1 and the current
account lookup identify only a plan, so Pro $200 rows and their known plan
aliases remain unusable even with a new verification date or an extra cohort
field. Both paths must carry a reliable cohort discriminator before such rows
can supply totals. The same refusal applies to directly constructed in-memory
tables. Other plans may use their own verified rows; a plan with no usable rows
has no assumed allowance, and the bundled table is empty.

Every Chat bucket is grouped the way Codex's Spark lanes are: the thing
being metered is the group header — Image Generation, Deep Research,
GPT-6 Astra Pro, GPT-5.6 Sol Pro, Pro Models — and its window (Daily,
Weekly, Monthly) is the row. A feature whose window is not known yet keeps
the feature name as its row and has no group.

"Sync saved Chat history across devices" in OpenAI settings is the switch,
on by default. When a verified allowance supplies a counting window, the
reader lists the account's saved conversations
newest first, stops at the first one not updated inside the last week, skips
Work rows (`conversation_origin` `tpp` or `flora`) and temporary chats, and
fetches only conversations whose revision changed, at most 24 per refresh
and within 25 seconds. Each user turn is charged to the model of its final
answer, once, however often it was regenerated. Only hashed ids, times and
model slugs are cached, under `~/.vibebar/chatgpt_chat_history.json`.

Each bucket is the count inside a window ending now, against the published
total, marked estimated. Its reset is the moment the count next falls: the
oldest message still inside the window, plus the window — and a whole window
from now when nothing has been spent. That is the rolling shape the service
itself reports for the feature allowances it does time, and it gives the Pro
rows the same pace, forecast and reset history every other quota row has.
While part of the window is unread — the budget ran out, a fetch failed, or
the list was cut short — the row shows the count and "history sync is
incomplete" instead of a percentage. A throttled model overrides the count
with the service's own exhausted state and reset time; a shared allowance
is treated as exhausted only when every model it covers is. An individual
model's throttle also remains visible when only a shared allowance is known.

Without a verified total, the client still shows any service-reported model
throttle with zero remaining messages and the reset time it was given. Its
total, used count and window stay unknown, so the row has no percentage,
forecast or inferred rolling reset. An empty `model_limits` list supplies no
full-quota claim. Saved history is not read when there is no verified window
to count against. Known Astra and Sol throttles keep the existing selectable
field IDs, `gpt6_pro_weekly` and `sol_pro_daily`, and their model groups. The
historical daily and weekly suffixes preserve selection identity and supply no
window duration.

Temporary chats, deleted conversations and turns
whose answer never finished are not counted; the settings pane reports the
excluded Work conversations and unclassified turns.

## Subscription labels

Settings > System > Subscription name format controls plan labels across
providers. The five formats show the product and tier with or without the
multiplier, the tier alone, or the multiplier alone. ChatGPT's price tier is
part of its plan name: Pro 200 stays Pro 200 in every compact format, and
full names read ChatGPT Pro 200. Plans with a published multiplier still
support the five formats (Claude Max 20x, Claude Max, Max, Max 20x, and 20x).
Custom labels take precedence. This is a display choice and never changes
the account or plan used by quota learning.

## Reset records

Reset history retains the before/after usage, previous and new deadlines, and
the observation interval. Scheduled resets have no extra marker. Semantic icons identify early resets
with a new deadline, early refills with an unchanged deadline, confirmed
reset-credit use, and uncertain transitions. Records are available from the history strip and comparison card in both the
popover and Workbench. The compact list shares its detail-popover shell with
cost analytics.

Codex's reset-credit endpoint supplies all available expiry dates and confirmed
`redeemed_at` receipts. The UI lists each expiry. Only a confirmed redemption in
a short matching observation interval attributes a quota transition to a credit;
a falling available count alone cannot. Unmatched receipts remain visible in
the journal. Earlier cycles remain readable, with missing details marked.

## Isolated demo

```sh
python3 Scripts/chatgpt_chat_preview.py --output /tmp/vibebar-chat-preview
VIBEBAR_REVIEW_BUILD=1 ./Scripts/build_app.sh release
open ".build/Vibe Bar Chat Review.app"
```

The review app has a separate identity, `com.astroqore.VibeBar.ChatReview`, and
uses synthetic data with provider polling disabled. It coexists with the
installed app. No merge or release is implied by building this demo.

The localization catalog carries the allowance, reset-record, history,
and subscription-format strings; see `Package.swift` for the pinned version.
