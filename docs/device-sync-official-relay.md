# Device sync on the Vibe Bar relay

> **Status: preview.** This page describes the app side, which ships in
> this build. The parts it depends on are not released yet:
>
> - The hosted control plane and relay behind **Use the Vibe Bar relay**
>   are not live. Until they are, signing in or creating a group on that
>   path fails; choose **Use my own relay**.
> - Suspension (`403 workspace_suspended`) needs a relay version that can
>   suspend a group. Current self-hosted relay releases never send it.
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
   region names only.
   With one node there is nothing to choose. To change the region after the
   group exists, create a new group and pair every device again.
4. **Create.** `POST /api/v2/bootstrap` sends
   `{signing, agreement, region, request_id}` — the two public keys, the
   region id and a random id for this creation — with the platform token.
   The answer `{workspace, device, token, relay_url}` is the first device's
   relay credential; the existing first-device path then publishes roster
   version 1 to that relay directly, signed with this Mac's key and the
   recovery key.

## Retries and answers

One creation keeps one `request_id` from the moment the sheet opens until it
closes, so a retry never makes a second group:

| Answer | What Vibe Bar does |
| --- | --- |
| No answer (connection lost, timeout) | Retries with the same id, with backoff. |
| `503` with `Retry-After` of at most a minute | Waits at least that long, retries with the same id. |
| `503` with a longer `Retry-After` | Stops without retrying and shows the error; **Retry** sends the same id again. |
| `503` without `Retry-After` | Retries with the same id, with backoff. After a few tries it stops and **Retry** tries again, still with the same id. |
| `503 pending_reconciliation` | Says the server has not finished an earlier attempt. **Start a New Attempt** makes a new id. |
| `409 workspace_exists` | Says the account already has a group and to pair from a Mac in it. **Create Another Group** sends `new: true` with a new id. |
| `403 workspace_limit` | Says the account has its five groups. |
| `409 region_mismatch` | Names the region the id was first used in and, when that region is in the list, selects it; **Create Group** then sends the same id there. A new id would get the same answer, so none is made. |
| `429` | Asks to wait a minute. |
| `401` | Forgets the token and asks you to sign in again. |

A credential the control plane issued is kept in memory until the group is
created, so a failure while publishing the roster retries with that
credential rather than asking for a new one.

## Your own control plane

**Use a different control center** takes another control-plane origin. It
must be a bare `https` origin: no user name, password, path, query or
fragment. Redirects are never followed. The sign-in token is stored per
control plane, so one is never sent to another. Once a sign-in there works,
`deviceSync.controlPlane` in `settings.json` remembers it, and the token
kept for the control plane it replaces is deleted from the Keychain.

## Privacy

Nothing reaches a control plane until you choose the Vibe Bar relay and
press **Sign In with GitHub**. What it receives: the GitHub sign-in it runs
itself, this Mac's platform token, its two public keys, the region and the
request id. It never receives usage, session data, a private key or the
recovery key. The relay stores only end-to-end encrypted records, as on
any other relay. **Sign Out** (in the sheet, or in Settings › Device Sync)
revokes the token on the control plane and deletes it from the Keychain;
the group keeps syncing. It deletes the token even while syncing is paused
or stopped, and in Privacy Mode it only deletes it, without contacting the
control plane.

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
control-plane address rules, answer mapping, latency ordering and every
branch of the retry rules, and `DeviceSyncRoleTests` the roster roles and
their device-list tags; both need no environment.

The others start real processes and skip unless their variables are set:

| Test | Needs |
| --- | --- |
| `OfficialRelayIntegrationTests` | `VIBEBAR_RELAY_SOURCE`: a `vibebar-relay` checkout. Signs in, lists regions, bootstraps with a lost first answer and syncs a second device against a loopback stand-in for the control plane and the real loopback relay. |
| `DeviceSyncSuspensionTests` | `VIBEBAR_RELAY_SOURCE`, pointing at a relay source that has the suspend route. Suspends and resumes a workspace through the relay's administration API. |
| `DeviceSyncProbeWriterTests` | `VIBEBAR_PROBE_SOURCE` (a `vibebar-probe` checkout with the `join` command) and `VIBEBAR_RELAY_SOURCE`; also `VIBEBAR_PROBE_PYTHON` (a Python 3.10+ interpreter with `cryptography`) unless the probe checkout has `.venv/bin/python`. |

The loopback relay runs with `<VIBEBAR_RELAY_SOURCE>/.venv/bin/python`
unless `VIBEBAR_RELAY_PYTHON` names another interpreter with
`cryptography`; with the source set and neither interpreter present, the
relay tests fail rather than skip.
