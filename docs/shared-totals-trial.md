# Shared totals trial on two or three Macs

Use a trusted build made from the same reviewed commit on every trial Mac.
The trial shares the normal bundle identifier, data directory and signing
procedure. It uses the existing sync group and credentials. A change in
signing identity or an ad-hoc signature can still cause a macOS permission
prompt. Never run the two builds concurrently.

## Build and verify

From a clean checkout of the chosen commit, run either pair of commands.
Both write the same output path. Preserve a verified standard build for
rollback before building the trial. Neither command launches the app.

```sh
./Scripts/build_app.sh release --no-launch
python3 Scripts/check_shared_totals_build.py standard ".build/Vibe Bar.app"
```

```sh
./Scripts/build_app.sh release --shared-totals-trial
python3 Scripts/check_shared_totals_build.py trial ".build/Vibe Bar.app"
```

The checker reads the compiled policy and bundle identifier. Trial builds
show **Trial** in About and Settings and do not start Sparkle. Use manual
replacement for the duration of the trial. A standard rebuild of the same
commit restores the standard update policy. Do not publish a trial through
the release pipeline.

## Before installation

1. Record the commit, versions, group membership, usage-sync preference,
   selected devices and local time zone on every Mac. Record the current
   group and per-device cost and token totals for today, seven days and
   thirty days. Keep these records private.
2. Quit Vibe Bar on each Mac. Make a private backup of the entire
   `~/.vibebar/sync` directory, including SQLite sidecars. Keep each
   backup with its original Mac. Never copy a live writer identity onto
   another machine or roll back a live sync cursor.
3. Verify the backup and the standard rollback app. Replace only the
   application bundle while the app is closed. Keep the data directory.
   Confirm the Trial label before enabling shared totals.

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

## Safe exit

1. While still on trial builds, stop sharing each Linux history. Wait for
   sync and verify on **every other Mac** that its shared contribution has
   disappeared. Keep the trial installed if withdrawal is still pending.
2. Turn off shared totals explicitly on every Mac, including automatic
   followers. Leave ordinary usage sync as intended. Confirm that each
   Mac is calculating locally and review the recorded totals again.
3. Quit the app and replace it with the verified standard build of the
   same commit, or a compatible build **containing #630 or later**.
   Standard builds do not adopt or publish shared totals. They can settle
   retired history batches and deliver outstanding withdrawals. Saved
   choices persist, so future trial builds respect explicit opt-out.
4. Verify ordinary usage sync and the standard update channel on every Mac.
   **Never delete the sync directory to exit.** If an earlier release was
   installed accidentally, stop it and recover with a compatible build
   before continuing. Preserve evidence and ask for help before restoring
   any backup.
