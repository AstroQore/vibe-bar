# Device sync on the Vibe Bar relay

> **Status: preview.** This page describes the app side, which ships in
> this build. The parts it depends on are not released yet:
>
> - The hosted control plane and relay behind **Use the Vibe Bar relay**
>   are in early access: they create groups only for admitted accounts.
>   Any other account can sign in but gets `403 access_closed` on create;
>   choose **Use my own relay**.
> - Suspension (`403 workspace_suspended`) needs a relay version that can
>   suspend a group. Self-hosted relay releases before that never send it.
> - A Linux probe can join as a write-only device only from a probe
>   release with the `join` command; no release has it yet. Current probes
>   use the previous remote feature.
> - The iPhone app has not been released.

Setting up the first Mac of a device sync group offers two paths:

- **Use the Vibe Bar relay** (the default). Sign in with GitHub; Vibe Bar
  picks the nearest region, creates the group on the hosted relay and
  provisions this Mac as its first device.
- **Use my own relay.** Unchanged: run `vibebar-relay-admin
  add-v2-first-device` on your relay, then enter the relay address, the
  group ID and the credential file.

Every later device — a Mac, an iPhone, a Linux probe — joins with a pairing
code from a Mac that is already in the group, on either path. No account is
involved in joining, and syncing never uses the sign-in.

After approval, the joining device saves each page of history with its
cursor. A retry resumes from that checkpoint if the interruption happened
before the next relay response was processed, for example after a connection
loss or an app restart. Rejected responses, including HTTP 429 and 5xx, discard staged
progress while retaining the verified roster chain, so a relay restart late
in a long download can cause it to start again from the beginning.
A detected roster fork requires leaving the local workspace before pairing
again. The device verifies the admission and current rosters before
installing membership. Normally it reads history once. If the first
member drain rejects the feed or detects an incomplete readable stream,
it can replay from the beginning at most once while keeping verified and
visible data. Later drains follow ordinary member sync. A stream omitted
entirely without an error, a known checkpoint, or an advertised head cannot
be detected, just as in an ordinary catch-up. If the roster adds a read grant,
the device revisits earlier pages for history it could not yet read.
If revocation arrives after records become visible, those records remain
readable until that device clears its local workspace.

## What happens

1. **Recovery key.** The sheet first makes this Mac's two key pairs and the
   recovery key, and asks you to confirm you saved it. Nothing is sent
   before that box is ticked.
2. **Sign in.** **Sign In with GitHub** opens
   `<control plane>/api/v1/auth/github/start?client=native&code_challenge=…&code_challenge_method=S256`
   in a system web sheet (`ASWebAuthenticationSession`). The PKCE verifier
   and its S256 challenge are made on this Mac for this one sign-in. The
   sheet ends at `vibebar://auth/callback?code=…` (or `?error=…`); Vibe Bar
   accepts only that exact shape, then posts the code and the verifier to
   `/api/v1/auth/token` and keeps the platform token it gets back in the
   Keychain Vault. The GitHub token stays with the control plane.

   The web sheet is *ephemeral*: it does not share cookies with your
   browser. You type your GitHub password once per group, and in return the
   sheet never silently picks whichever GitHub account your browser happens
   to be signed in to and leaves no control-plane cookie behind.
3. **Region.** `GET /api/v2/regions` lists the relay nodes (Vibe Bar reads
   at most 32). Vibe Bar times three `GET /health` requests to each node's
   relay in parallel, with a short timeout, and preselects the fastest; nodes
   that do not answer go last. Until the timing finishes the menu shows the
   region names only. Each timing reads only the status line of the answer
   and drops the connection; no body is kept.
   With one node there is nothing to choose. Once the control plane has
   issued a relay credential for this creation, the menu is locked: the
   choice is made. To change the region after the group exists, create a new
   group and pair every device again.
4. **Create.** `POST /api/v2/bootstrap` sends
   `{signing, agreement, region, request_id}` — the two public keys, the
   region id and a random id for this creation — with the platform token.
   The answer `{workspace, device, token, relay_url}` is the first device's
   relay credential; the existing first-device path then publishes roster
   version 1 to that relay directly, signed with this Mac's key and the
   recovery key. If the relay's operator has suspended the new group by then
   (`403 workspace_suspended`), that is not an error: the credential and the
   roster still to be published stay stored, syncing starts and keeps asking
   with the suspension back-off, and the sheet ends on "The service has paused
   this group" and stays there for as long as the group is paused, whether or
   not roster version 1 went out before the pause. The group finishes by itself once it is resumed, without
   another press; pressing Create Group again in the meantime waits on the
   same back-off, and once the roster is out it simply succeeds. An ordinary
   failure at that point (the relay cannot be reached) is handled the same
   way: see [An unfinished creation](#an-unfinished-creation).

## An unfinished creation

Once the relay credential and the signed roster version 1 are stored, the
group needs nothing more from the person or the control plane: no new keys,
no second request and no other recovery key. Whenever Vibe Bar finds such a
stored creation — right after a creation that failed to publish the roster,
at launch, and when Set Up the First Mac is opened — it starts syncing, and
the running loop publishes the stored roster by itself as soon as the relay
answers (`DeviceSyncEngine.unfinishedBootstrap`, then `start`). Until then:

- Settings › Device Sync shows the group, with this Mac waiting, offline or
  paused and the relay's state, and **Leave** — not the set-up card.
- The first-Mac sheet makes no keys and offers no second creation: it shows
  "Creating the group…" (or the relay's state) with the group id and the
  relay address, and **Done**. When the roster goes out while it is open, it
  ends on "The group is ready" — or on the paused state, for as long as the
  group is paused: "ready" needs this Mac to be a member of a group that is
  not paused (`DeviceSyncCreatedOutcome`).
- The recovery key confirmed before the creation is the one the stored roster
  carries; nothing asks to save another.

This holds for the Vibe Bar relay and for your own relay alike. **Leave** is
the way to abandon a stored creation: it removes the stored keys and
credential, and the next Set Up the First Mac starts from new keys. On the
Vibe Bar relay the creation's request id stays kept after leaving, so that
creation is re-issued under the same id rather than made again.

## Retries and answers

One creation keeps one `request_id` until its roster is published, across a
closed and reopened sheet too (see below), so a retry never makes a second
group:

| Answer | What Vibe Bar does |
| --- | --- |
| No answer (connection lost, timeout) | Retries with the same id, with backoff. |
| `503` with `Retry-After` of at most a minute | Waits at least that long, retries with the same id. |
| `503` with a longer `Retry-After` | Stops without retrying and shows the error. **Retry** sends the same id again, but not before that time: pressed earlier, the sheet says "Trying again at …" and waits, and **Cancel** stops the wait without leaving the sheet. |
| `503` without `Retry-After` | Retries with the same id, with backoff. After a few tries it stops and **Retry** tries again, still with the same id. |
| `503 pending_reconciliation` | Says the server has not finished an earlier attempt. **Start a New Attempt** makes a new id. |
| `409 workspace_exists` | Says the account already has a group and to pair from a Mac in it. **Create Another Group** sends `new: true` with a new id. |
| `403 workspace_limit` | Says the account has its five groups. |
| `403 access_closed` | Says the Vibe Bar relay is not open to this account yet (early access) and to use your own relay. Nothing was created; it is not retried and **Retry** is not offered. |
| `409 region_mismatch` | Names the region the id was first used in. When that region is in the list it selects it, and **Create Group** sends the same id there. When it is not, the menu is locked and **Create Group** sends the same id without a region, which keeps the node the server saved for it. A new id would get the same answer, so none is made. |
| `400 unknown_region` | Says the region is no longer offered and reads the region list again. |
| `409 token_conflict` | Says something went wrong; **Retry** sends the same id, which returns the newest credential. |
| `429` | Asks to wait a minute. |
| `401` | Forgets the token and asks you to sign in again. |

No request is ever sent before the last `Retry-After` has passed, whether the
retry is automatic or yours, however long it is; only a `Retry-After` over a
day is read as a day, a sanity ceiling against a broken header. Vibe Bar
retries by itself only when the wait is at most a minute.

A credential the control plane issued is kept in memory until the engine has
stored it with the signed roster; from then on a failure while publishing the
roster is the engine's to retry (see above), so it never asks for a new one.
It belongs to the sign-in that
asked for it: signing out, or signing in as another account or at another
control plane, forgets it. If the control plane is asked
again anyway — after a sign-out and sign-in, say — it re-issues the
credential for the same device with a new relay token and the old one stops
working; Vibe Bar then replaces the token it stored with the new one before
it publishes the roster (`DeviceSyncEngine.bootstrap`).

The unfinished attempt — its request id, whether it asked for another group,
the region the server bound the id to, the time the server's last
`Retry-After` ends (as a wall-clock time), whose sign-in it is (the
control plane's address and the account id) and, once the credential is
issued, the group id it was issued for — is kept inside that control
plane's Keychain entry, beside the sign-in token. None of it is a secret, and
no new file appears. It is written before the first request with that id is
sent, and if it cannot be written nothing is sent: a Keychain that refuses
shows the generic "something went wrong" error and **Create Group** tries the
write again with the same id, and a Keychain that no longer holds this
sign-in asks you to sign in again. A `Retry-After` that arrives during an
automatic retry is written there too before Vibe Bar waits it out, so closing
the sheet or quitting during that wait keeps it. A reopened first-Mac sheet signed in as
the same account at the same control plane resumes it: the same id, sent with
the reopened sheet's newly made public keys, which the control plane accepts
for the same id until the roster is published, and not before the stored
`Retry-After` time — a time already past means no wait, and one more than a
day away (a clock that was changed) is read as a day. It is removed when the roster is published — by
the sheet that created the group, or, for a creation the engine finished
later (after a closed sheet, a relaunch or a pause), once this Mac is a
member of the group the attempt names — when
you choose **Start a New Attempt** or **Create Another Group** (the new
attempt replaces it), and on **Sign Out** with the token. Another account or
another control plane never uses it, and signing in again as the same
account keeps it.

### Known limits

- The unfinished attempt goes with the token whenever the token goes: on
  **Sign Out**, and on a `401`, which deletes the token. An attempt the next
  sign-in can no longer resume uses a new id; for **Create Another Group**
  whose answer was lost, that leaves the first group behind as an empty group
  the owner can delete.
- A creation the engine finishes later keeps its attempt until the roster
  goes out, so a group left before then is re-issued under the same id
  rather than made again. An attempt written by an earlier build, without
  the group id, is not removed when that roster goes out, only on the next
  new attempt or sign-out; sending it again gets `409 workspace_exists`, the
  same answer a new id would get.
- The control plane names the relay. Vibe Bar uses the `relay_url` the
  bootstrap answer carries, after checking that it is an `https` origin,
  without comparing it with the region that was listed.

## Your own control plane

**Use a different control center** takes another control-plane origin. It
must be a bare `https` origin: no user name, password, path, query or
fragment. Redirects are never followed. The sign-in token is stored per
control plane, so one is never sent to another. Once a sign-in there works,
`deviceSync.controlPlane` in `settings.json` remembers it, and the token
kept for the control plane it replaces is deleted from the Keychain first,
then revoked there (best effort, not in Privacy Mode) with the copy taken
before the delete, so signing back in there never loses the new token.

## Privacy

Nothing reaches a control plane until you choose the Vibe Bar relay and
press **Sign In with GitHub**. What it receives: the GitHub sign-in it runs
itself, this Mac's platform token, its two public keys, the region and the
request id. It never receives usage, session data, a private key or the
recovery key. The relay stores only end-to-end encrypted records, as on
any other relay. **Sign Out** (in the sheet, or in Settings › Device Sync)
revokes the token on the control plane and deletes it from the Keychain;
the group keeps syncing. It deletes the token even while syncing is paused
or stopped, and in Privacy Mode — where Settings › Device Sync still shows
the account with its **Sign Out** button — it only deletes it, without
contacting the control plane. If the Keychain does not delete it, Vibe Bar
stays signed in and says that something went wrong.

## When the service pauses a group

If the relay's operator suspends a group, the relay answers every request
with `403 workspace_suspended`. Vibe Bar keeps all data, keys and anything
waiting to be sent, keeps trying with a growing delay (up to five minutes),
and shows "The service has paused this group" in Settings and on the Devices
page. When the group is resumed, syncing continues and the waiting changes
go out. Any other `403` is still a refusal.

## Linux probes

A probe joins with a pairing code like any device. The approving Mac shows
it as a server that only sends usage: it is granted `device` and `usage`
write access and can read nothing. The device list tags it apart from full
devices and view-only devices.

## Testing

`OfficialRelayTests` covers PKCE (the RFC 7636 vector), callback parsing,
control-plane address rules, answer mapping, latency ordering, every branch
of the retry rules (a Retry pressed before `Retry-After` included), the
unlisted region mismatch, a creation tied to its sign-in and a sign-out the
Keychain refused, an attempt resumed from the Keychain after a closed sheet
(same id, new keys; removed after completion; never another account's; the
stored `Retry-After` time waited out, a past one ignored, a far one cut to a
day; an older record without it still read), an id the Keychain refused to
keep never sent, and
the old token deleted before it is revoked, and `DeviceSyncRoleTests` the roster roles and their
device-list tags; `DeviceSyncFinishingDecisionTests` covers the choice
between finishing a stored creation and making new keys, Settings showing a
stored creation as the group, and the group id kept with the attempt (an
older record without it still read). None of them needs an environment.

The others start real processes and skip unless their variables are set:

| Test | Needs |
| --- | --- |
| `OfficialRelayIntegrationTests` | `VIBEBAR_RELAY_SOURCE`: a `vibebar-relay` checkout. Signs in, lists regions, bootstraps with a lost first answer and syncs a second device against a loopback stand-in for the control plane and the real loopback relay; and publishes the roster with a re-issued credential after the first publish failed. |
| `DeviceSyncSuspensionTests` | `VIBEBAR_RELAY_SOURCE`, pointing at a relay source that has the suspend route. Suspends and resumes a workspace through the relay's administration API: a group in use (relaunched while suspended), and a first Mac suspended between being issued its credential and publishing its roster. |
| `DeviceSyncUnfinishedBootstrapTests` | `VIBEBAR_RELAY_SOURCE`. Stops the relay after the first Mac stored its credential and roster, relaunches the engine over the same store and keychain, brings the relay back and sees the group finish without new keys or another `bootstrap`; and leaves a stored creation. |
| `DeviceSyncProbeWriterTests` | `VIBEBAR_PROBE_SOURCE` (a `vibebar-probe` checkout with the `join` command) and `VIBEBAR_RELAY_SOURCE`; also `VIBEBAR_PROBE_PYTHON` (a Python 3.10+ interpreter with `cryptography`) unless the probe checkout has `.venv/bin/python`. |

The loopback relay runs with `<VIBEBAR_RELAY_SOURCE>/.venv/bin/python`
unless `VIBEBAR_RELAY_PYTHON` names another interpreter with
`cryptography`; with the source set and neither interpreter present, the
relay tests fail rather than skip.
