# Releasing Vibe Bar

Vibe Bar releases are built from a versioned tag and uploaded to a draft
GitHub Release. The release remains a draft until a maintainer checks the
assets and publishes it in the GitHub UI. The same signed Sparkle appcast
serves two update channels:

- **Main** is Sparkle's untagged default channel and contains stable releases.
- **Dev** uses the `dev` Sparkle channel. Dev users also receive Main releases
  because Sparkle always includes the default channel.

The same workflow supports both today's ad-hoc signature and a future
Developer ID + notarization setup. Neither path enables the App Sandbox;
`Resources/VibeBar.entitlements` must remain an empty plist because the misc
provider integrations require the current unsandboxed runtime.

## Prepare a version

The Mac app uses CalVer. Libraries consumed by other repositories
(`vibe-bar-i18n`, `agent-session-kit`, `vibebar-protocol` and
`VibeBarSyncKit`) keep SemVer for their APIs. Consumers of
the in-tree SyncKit should pin a revision until a separate SemVer release
is available. A zero-padded month such as `0105` is invalid in SemVer.

- `CFBundleShortVersionString` is `YY.MMDD.R` in Asia/Shanghai (UTC+8).
  January 5 starts at `26.0105.1` in 2026. Main releases and Dev prereleases
  share one counter. Only publication counts. Local builds, bare tags and
  abandoned drafts leave the next number available.
- `CFBundleVersion` stays a globally increasing integer. Sparkle compares
  this value with `sparkle:version`. Build 129 follows 1.12.1 build 128.
  Putting 26.1226.1 in the build field would compare below 128.

Use Python 3.9+ and an authenticated GitHub CLI. The helper reads published
GitHub release tags across both channels. Dev tags carry the build number.
For Main the helper reads the plist at the highest numeric Main tag.

```sh
./Scripts/next_version.py          # preview both values
./Scripts/next_version.py --apply  # write Resources/Info.plist
```

Merge the version bump through a PR, then tag that commit. For example,
a first Dev release on December 26, 2026 uses build 129:

```sh
git tag -a v26.1226.1-dev.129 -m "Vibe Bar 26.1226.1 Dev build 129"
git push origin v26.1226.1-dev.129
```

After publishing it, run the helper again and merge the new bump. A Main
release later that day uses build 130:

```sh
git tag -a v26.1226.2 -m "Vibe Bar 26.1226.2"
git push origin v26.1226.2
```

Run `./Scripts/release_app.sh --check-only --channel main v26.1226.2`
with the intended channel and tag before tagging and again before publishing.
The same check runs in CI before certificate import and during packaging.
It requires a real date through today, the next serial without gaps, a
numeric version above all published tags and a higher integer build.
An older draft can be rerun while it still meets those checks. Publish one
draft at a time. If an abandoned tag occupies the proposed name, resolve
that conflict before proceeding. The helper never moves Git refs.
Ordinary builds can still use the checked-in 1.x plist. Release validation
requires CalVer immediately.

## What the workflow does

`.github/workflows/release.yml` runs on GitHub's macOS 26 runner. It:

1. checks out the tagged source and reports the active toolchain, including
   `actool`, which compiles the app icon;
2. optionally imports a Developer ID certificate;
3. runs the complete Swift test suite;
4. builds and signs the release app, compiling `Resources/AppIcon.icon`
   into `Assets.car` before signing;
5. verifies the compiled icon (`Assets.car`, the `AppIcon.icns` fallback
   and `CFBundleIconName`), the strict code signature, and rejects
   sandboxed entitlements;
6. optionally notarizes and staples a Developer ID build;
7. creates an architecture-labelled ZIP and SHA-256 checksum;
8. preserves the current shared appcast, signs the ZIP with Sparkle's EdDSA
   key, and adds either a Main or `dev` appcast item; and
9. creates or updates a draft GitHub Release, marking Dev drafts as
   prereleases.

Review the generated draft and then select **Publish release** on GitHub.
Re-running the workflow for the same tag replaces its assets. Draft releases
do not become the live update feed. Once a versioned release is published,
`.github/workflows/publish-update-feed.yml` queries the published releases,
selects the newest Main and newest Dev archive, and reconstructs the shared
feed from those channel heads before committing it to the machine-managed
`updates` branch. Workflow concurrency only serializes branch writes; feed
correctness does not depend on every release event remaining queued. A later
run always sees all published releases and repairs the complete two-channel
feed.

## Release assets

The reusable local entry point is:

```sh
./Scripts/release_app.sh --channel main v26.1226.2
./Scripts/release_app.sh --channel dev v26.1226.1-dev.129
```

It writes architecture-labelled files under `.build/release/`, for example:

```text
Vibe-Bar-26.1226.2-macOS-arm64.zip
Vibe-Bar-26.1226.1-dev.129-macOS-arm64.zip
appcast.xml
```

Pass `--base-appcast <path>` (or set `VIBEBAR_BASE_APPCAST`) to merge an
existing shared feed. CI downloads the current `updates` branch appcast
automatically. Do not use the single-release appcast as a replacement for the
shared feed unless it was generated from that base.

`Scripts/generate_update_feed.sh` is the narrower publication-time companion:
it takes one already reviewed release ZIP, validates the tag against the
version embedded in that archive, adds the item without pruning the supplied
base appcast, and signs it without rebuilding or replacing the release asset.
The publication workflow invokes it once per available channel head.

Without signing credentials this produces an ad-hoc-signed build. GitHub can
host that build, but Gatekeeper will require users to approve it manually.
The archive still requires a Sparkle EdDSA signature; this protects in-app
updates independently of the optional Apple Developer ID signature.

## Sparkle update signing

Generate one organization-scoped Sparkle key on a trusted maintainer Mac:

```sh
.build/artifacts/sparkle/Sparkle/bin/generate_keys \
  --account astroqore-vibe-bar
```

Keep the printed public key in `Resources/Info.plist` as `SUPublicEDKey`.
The private key remains in the login Keychain. For GitHub Actions, export it
to a temporary permission-restricted file, save its contents as the repository
Actions secret `SPARKLE_ED_PRIVATE_KEY`, and immediately delete the temporary
file. Never commit or print the private key.

Local releases use the `astroqore-vibe-bar` Keychain account by default.
CI exposes `SPARKLE_ED_PRIVATE_KEY` only to the release-asset build step,
passes it to Sparkle over standard input, and fails before packaging when the
secret is absent. The value is not written to the checkout, command line,
release assets, or workflow output. `Scripts/release_app.sh` also rejects an
appcast that lacks an EdDSA archive signature or the expected build number.

The shared feed URL embedded in new builds is:

```text
https://raw.githubusercontent.com/AstroQore/vibe-bar/updates/appcast.xml
```

Each published release must contain the ZIP, its checksum, and the combined
`appcast.xml`. The `updates` branch is workflow-owned; do not edit its
appcast by hand. Existing builds that still use GitHub's `releases/latest`
feed bootstrap into the new system from the Main release's own appcast asset.

## Enable Developer ID signing and notarization

After joining the Apple Developer Program, export a **Developer ID
Application** certificate as a password-protected `.p12`. Add these Actions
repository secrets:

| Secret | Value |
| --- | --- |
| `MACOS_CERTIFICATE_P12` | Base64-encoded `.p12` file |
| `MACOS_CERTIFICATE_PASSWORD` | Password used when exporting the `.p12` |
| `APPLE_ID` | Apple Developer account email |
| `APPLE_TEAM_ID` | Apple Developer team ID |
| `APPLE_APP_PASSWORD` | App-specific password used by `notarytool` |

For example, encode the certificate locally without printing it:

```sh
base64 -i DeveloperID.p12 | pbcopy
```

Once `MACOS_CERTIFICATE_P12` is present, the workflow refuses to create a
half-configured public build: it requires the certificate password and all
three notarization credentials, signs with hardened runtime, waits for Apple
notarization, staples the ticket, and assesses the finished app with
Gatekeeper.

For a local Developer ID release, import the certificate into the login
Keychain and store notarization credentials once:

```sh
xcrun notarytool store-credentials "vibebar-release"
VIBEBAR_CODESIGN_IDENTITY="Developer ID Application: Example (TEAMID)" \
VIBEBAR_NOTARY_KEYCHAIN_PROFILE="vibebar-release" \
./Scripts/release_app.sh --channel main v26.1226.2
```

Never commit certificates, passwords, Apple IDs, team IDs, or notarization
profiles to the repository.
