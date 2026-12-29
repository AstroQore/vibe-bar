# Shared totals trial on two or three Macs

Standard builds after `v26.1228.2-dev.133` offer shared totals too, so an
ordinary Dev update is enough to try them. A trial build differs only in its
**Trial** label and in not updating itself. The stages, the mixed-version
notes and the safe exit below apply to both. To leave, stop sharing and turn
shared totals off; replacing the app with a standard build no longer turns
them off.

Use a trusted build made from the same reviewed commit on every trial Mac.
The trial shares the normal bundle identifier, data directory and signing
procedure. It uses the existing sync group and credentials. A change in
signing identity or an ad-hoc signature can still cause a macOS permission
prompt. Never run the two builds concurrently.

## Build and verify

**Do not roll back to public dev.133 after sharing Linux history.**
`v26.1228.2-dev.133` predates #630. It lacks safe retirement of outstanding
history work. A Mac that never ran the trial may stay on that build.

Use one clean checkout. First build, verify and save the standard app
outside the build directory. Record its commit. Stop if any command fails.

```sh
test -z "$(git status --porcelain)" || exit 1
commit=$(git rev-parse HEAD)
kit="$HOME/Desktop/VibeBar-$commit"
mkdir -m 700 "$kit"
./Scripts/build_app.sh release
python3 Scripts/check_shared_totals_build.py standard ".build/Vibe Bar.app"
codesign --verify --deep --strict ".build/Vibe Bar.app"
ditto ".build/Vibe Bar.app" "$kit/Vibe Bar.app"
codesign --verify --deep --strict "$kit/Vibe Bar.app"
printf '%s\n' "$commit" > "$kit/commit.txt"
```

Then build the trial from that same unmodified commit. The two outputs
have different paths but the same identity. The standard build ends with a
smoke test: it starts a copy for ten seconds in a temporary demo home, away
from the installed app's data. The trial build is not started, so test it on
the second Mac as described below.

```sh
test "$(git rev-parse HEAD)" = "$commit" || exit 1
test -z "$(git status --porcelain)" || exit 1
./Scripts/build_app.sh release --shared-totals-trial
python3 Scripts/check_shared_totals_build.py trial ".build/Vibe Bar Trial.app"
codesign --verify --deep --strict ".build/Vibe Bar Trial.app"
ditto -c -k --sequesterRsrc --keepParent ".build/Vibe Bar Trial.app" "$kit/Trial.zip"
ditto -c -k --sequesterRsrc --keepParent "$kit/Vibe Bar.app" "$kit/Standard.zip"
(cd "$kit" && shasum -a 256 Trial.zip Standard.zip > SHA256SUMS)
```

Copy both archives, `commit.txt` and `SHA256SUMS` to the second Mac
through a trusted channel such as AirDrop. Use the same architecture.
Compare both SHA-256 values with the original Mac over a separate trusted
channel. Run these checks in a new, private receiving directory. Only
proceed if both archives report OK and both signatures verify.

```sh
shasum -a 256 -c SHA256SUMS
ditto -x -k Trial.zip .
ditto -x -k Standard.zip .
codesign --verify --deep --strict "Vibe Bar Trial.app"
codesign --verify --deep --strict "Vibe Bar.app"
```

The checker reads the compiled policy and bundle identifier. Trial builds
show **Trial** in About and Settings and do not start Sparkle. Use manual
replacement for the duration of the trial. A standard rebuild of the same
commit restores the standard update policy. Do not publish a trial through
the release pipeline.

### Try the trial build in a demo home

The second Mac has no build directory, so this also shows that the bundle
carries every resource it needs. Quit the installed app first, then run the
trial from the receiving directory. Synthetic data must appear and the
app must stay up for ten seconds. Quit it afterwards.

```sh
home=$(mktemp -d)
mkdir -p "$home/.vibebar"
: > "$home/VIBEBAR_DEMO_HOME.txt"
VIBEBAR_DEMO_HOME="$home" VIBEBAR_DEMO_SURFACE=popover \
  "./Vibe Bar Trial.app/Contents/MacOS/VibeBar"
```

## Before installation

1. Record the commit, versions, group membership, usage-sync preference,
   selected devices and local time zone on every Mac. Record the current
   group and per-device cost and token totals for today, seven days and
   thirty days. Keep these records private.
2. Before either swap, check for a downloaded or pending Sparkle update.
   Resolve it first. Quit Vibe Bar fully and confirm in Activity Monitor
   that the old process and its updater have exited. Make a private backup of the entire
   `~/.vibebar/sync` directory, including SQLite sidecars. Keep each
   backup with its original Mac. Never copy a live writer identity onto
   another machine or roll back a live sync cursor.
3. Verify the backup and the standard rollback app. With the app closed,
   move the installed `Vibe Bar.app` out of `/Applications`, then place the
   trial there **as `/Applications/Vibe Bar.app`**. Login items and MCP
   clients use that path, and two copies with one identifier could both
   start on the same data. Do the same when you go back. Keep the data
   directory.
4. Delete the unpacked copies and keep the archives. Check that
   `/Applications` holds one Vibe Bar and that it shows **Trial** before
   enabling shared totals.

## Trial stages

1. **Two Macs, no Linux sharing.** Enable usage sync on both. Enable
   shared totals on the Mac normally left awake. Leave the second Mac's
   choice untouched so it follows automatically. Check both totals after
   a publication. Record the publisher, timestamp and applied basis.
2. **Share one Linux history.** Use only its importing Mac. Check the
   historical days and that the same requests do not count twice. Resolve
   writer questions only when the machine identity is known. Let the
   publisher sleep, create new usage and check that the follower keeps
   authorized Linux history. Wake the publisher and watch recovery.
3. **Add the third Mac.** Check adoption, exclusions and a staggered burst
   of usage on each machine. Compare the same windows again. For a planned
   handoff, check the price and loss preview before committing.

During every stage watch for missing devices, disappearing historical
totals, duplicate requests, unexplained jumps, prolonged catch-up, repeated
refreshes, mismatched MCP and UI figures, CPU time, memory, disk pressure
and battery drain. Compare the same selection and time range. Note
withdrawals, pricing changes and frozen days separately. Stop expansion
if the results diverge or a withdrawn contribution reappears.

## Mixed-version groups

Ordinary sync can continue across the tested versions. During the trial, do
not approve or remove devices from a Mac on an older version; that has not
been tested. Expect different
totals on clients that do not adopt shared results. Keep one trial Mac
available to publish and handle consent. A successful sync indicator on
an older device does not confirm a Linux withdrawal.

| Participant | Expected behavior and evidence |
| --- | --- |
| Mac on `v1.12.1-dev.124` | Its actual SyncKit recognizes the roster, verifies the unknown `usage-summary` head and skips its payload. The unknown legacy hour is also skipped. Ordinary usage remains readable at the next signed head. |
| Mac on `v26.1228.2-dev.133` | Its codec recognizes both kinds. Its production reader does not adopt the shared result. It can coexist but cannot safely replace a trial build. |
| Later standard build | Offers shared totals like a trial build. It includes the rollback handling required by #630. |
| iPhone kernel `a9feea36` | This pin skips both new payloads and advances ordinary usage. The inspected mobile app calls `viewer.usageDays()` rather than adopting the manifest. A phone approved by an older Mac may lack a summary grant entirely. |
| Linux probe | V1 keeps uploading to its importer. V2 writer code at `9707870` accepted a signed roster extension in a synthetic probe test. Its own write grants remained exactly `device` and `usage`. It does not need summary keys or publish a summary. |

To reproduce the Mac and phone codec checks from a repository with the
historical tags and phone commit, run `python3 Scripts/check_usage_coexistence.py`.
The harness builds each historical kernel with its pinned localization
package, applies encrypted synthetic records to a temporary SQLite store,
and checks both visible checkpoints and decoded ordinary rows. This is a
codec and store test, not a physical-device installation test.

## Importer removal and consent

Removing the importing Mac keeps verified shared history. An interrupted
backfill leaves a gap after the last verified frontier. An incomplete
terminal head cannot supply new facts. A reader with a trusted prior set
can retain those facts and report a gap. A reader without that proof
reports unknown coverage until a verified result is available. If the
importer also published totals, have another full Mac take over.
Another full Mac can explicitly stop sharing the retained history. V1
does not transfer the importer role to another Mac.

## Safe exit

1. While still on trial builds, stop sharing each Linux history. Wait for
   sync and verify on **every other Mac** that its shared contribution has
   disappeared. Keep the trial installed if withdrawal is still pending.
2. Turn off shared totals explicitly on every Mac, including automatic
   followers. Leave ordinary usage sync as intended. Confirm that each
   Mac is calculating locally and review the recorded totals again.
3. Quit the app and replace it with the verified standard build of the
   same commit, or a compatible build **containing #630 or later**.
   With shared totals off, a build does not adopt or publish them. It can settle
   retired history batches and deliver outstanding withdrawals. Saved
   choices persist, so future trial builds respect explicit opt-out.
4. Verify ordinary usage sync and the standard update channel on every Mac.
   **Never delete the sync directory to exit.** If an earlier release was
   installed accidentally, stop it and recover with a compatible build
   before continuing. Preserve evidence and ask for help before restoring
   any backup.
