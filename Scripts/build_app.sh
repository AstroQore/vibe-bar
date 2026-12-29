#!/usr/bin/env bash
# Build Vibe Bar executable, wrap it into a proper .app bundle, and sign it.
# Usage: ./Scripts/build_app.sh [debug|release] [--shared-totals-trial] [--no-launch]
# Output: .build/Vibe Bar.app
#
# Signing defaults to ad-hoc for local builds. Public release automation can
# set VIBEBAR_CODESIGN_IDENTITY to a Developer ID Application identity; the
# same unsandboxed entitlements remain in force in both modes.
#
# VIBEBAR_ACTOOL overrides the asset compiler (default: `xcrun --find actool`).
# It exists so the failure path can be exercised without touching the
# toolchain — point it at a path that does not exist and the build must stop
# and leave no bundle behind.
#
# A build either produces a complete, signed bundle or none: once packaging
# starts, any failure removes the partial bundle (see `cleanup_on_exit`).
set -euo pipefail

CONFIG="${1:-release}"
if (( $# )); then shift; fi
case "$CONFIG" in debug|release) ;; *) echo "Expected debug or release" >&2; exit 2 ;; esac
BUILD=(swift build -c "$CONFIG")
EDITION=standard
NO_LAUNCH=0
for option in "$@"; do
    case "$option" in
        --shared-totals-trial)
            [[ "$CONFIG" == release && "$EDITION" == standard ]] || exit 2
            if [[ "${VIBEBAR_REVIEW_BUILD:-0}" == 1 ]]; then
                echo "Chat Review and Shared Totals Trial builds are mutually exclusive." >&2
                exit 2
            fi
            EDITION=trial
            NO_LAUNCH=1
            BUILD+=(-Xswiftc -DVIBEBAR_SHARED_TOTALS_TRIAL)
            ;;
        --no-launch) NO_LAUNCH=1 ;;
        *) echo "Unknown build option: $option" >&2; exit 2 ;;
    esac
done
SIGN_IDENTITY="${VIBEBAR_CODESIGN_IDENTITY:--}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

echo "==> swift build -c $CONFIG"
"${BUILD[@]}"

BIN_DIR="$("${BUILD[@]}" --show-bin-path)"

# Where a SwiftPM resource bundle keeps its files. The native build system
# writes the bundle flat (`X.bundle/pricing.json`); Swift Build — `swift
# build`'s default from Swift 6.4 — writes a real macOS bundle
# (`X.bundle/Contents/Resources/pricing.json`). Foundation's `Bundle` reads
# both, so the app's own lookups are unaffected; only this script's file
# checks have to ask which layout it was handed.
resource_root() {
    if [[ -d "$1/Contents/Resources" ]]; then
        printf '%s\n' "$1/Contents/Resources"
    else
        printf '%s\n' "$1"
    fi
}
EXEC_PATH="$BIN_DIR/VibeBar"
CORE_RESOURCE_BUNDLE="$BIN_DIR/VibeBar_VibeBarCore.bundle"
# The shared string catalogue's bundle, built from the `vibe-bar-i18n`
# package. Its `L10n` looks for it under the app's Contents/Resources.
I18N_RESOURCE_BUNDLE="$BIN_DIR/vibe-bar-i18n_VibeBarLocalization.bundle"
SPARKLE_FRAMEWORK_SOURCE="$(
    find "$ROOT/.build/artifacts/sparkle" \
        -type d \
        -path '*/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework' \
        -print \
        -quit
)"

if [[ ! -x "$EXEC_PATH" ]]; then
    echo "Executable not found at $EXEC_PATH" >&2
    exit 1
fi
if [[ ! -f "$(resource_root "$CORE_RESOURCE_BUNDLE")/pricing.json" ]]; then
    echo "Core resource bundle not found at $CORE_RESOURCE_BUNDLE" >&2
    exit 1
fi
if [[ ! -d "$I18N_RESOURCE_BUNDLE" ]]; then
    echo "Localization resource bundle not found at $I18N_RESOURCE_BUNDLE" >&2
    exit 1
fi
if [[ -z "$SPARKLE_FRAMEWORK_SOURCE" || ! -x "$SPARKLE_FRAMEWORK_SOURCE/Versions/B/Sparkle" ]]; then
    echo "Sparkle framework artifact not found after SwiftPM build." >&2
    exit 1
fi

APP_DIR="$ROOT/.build/Vibe Bar.app"
if [[ "$EDITION" == trial ]]; then
    APP_DIR="$ROOT/.build/Vibe Bar Trial.app"
elif [[ "${VIBEBAR_REVIEW_BUILD:-0}" == "1" ]]; then
    APP_DIR="$ROOT/.build/Vibe Bar Chat Review.app"
    EDITION=review
fi
ENTITLEMENTS="$ROOT/Resources/VibeBar.entitlements"
SPARKLE_FRAMEWORK="$APP_DIR/Contents/Frameworks/Sparkle.framework"

# Everything from here on runs under one EXIT trap. It always deletes the
# scratch directories (icon compile, smoke-launch home) and puts back the
# build-directory resource bundles the smoke launch hides. Unless the script
# reached its last line, it also deletes the bundle at "$APP_DIR": an
# unsigned or icon-less app left at the output path looks like a build.
packaging_complete=0
icon_work=""
smoke_home=""
restore_core_bundle() {
    if [[ -d "$CORE_RESOURCE_BUNDLE.packaging-smoke" ]]; then
        mv "$CORE_RESOURCE_BUNDLE.packaging-smoke" "$CORE_RESOURCE_BUNDLE"
    fi
    if [[ -d "$I18N_RESOURCE_BUNDLE.packaging-smoke" ]]; then
        mv "$I18N_RESOURCE_BUNDLE.packaging-smoke" "$I18N_RESOURCE_BUNDLE"
    fi
}
cleanup_on_exit() {
    local status=$?
    restore_core_bundle || true
    [[ -n "$icon_work" ]] && rm -rf "$icon_work"
    [[ -n "$smoke_home" ]] && rm -rf "$smoke_home"
    if [[ "$packaging_complete" != "1" && -e "$APP_DIR" ]]; then
        rm -rf "$APP_DIR"
        echo "Build failed; removed the incomplete bundle at $APP_DIR." >&2
    fi
    return "$status"
}
trap cleanup_on_exit EXIT

echo "==> packaging $APP_DIR"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"
mkdir -p "$APP_DIR/Contents/Frameworks"

cp "$EXEC_PATH" "$APP_DIR/Contents/MacOS/VibeBar"
cp "$BIN_DIR/VibeBarHook" "$APP_DIR/Contents/MacOS/VibeBarHook"
# A signed macOS app may only contain its conventional Contents tree. Core's
# pricing resolver explicitly discovers this SwiftPM bundle under Resources
# before falling back to Bundle.module for source builds and tests.
cp -R "$CORE_RESOURCE_BUNDLE" \
    "$APP_DIR/Contents/Resources/VibeBar_VibeBarCore.bundle"
# The string catalogue ships in the `vibe-bar-i18n` package's own resource
# bundle. It is packaged twice on purpose, and the two copies do different
# jobs. The bundle itself, under Resources, is what the package's `L10n`
# resolves through in an installed app (it looks there before ever reaching
# SwiftPM's `Bundle.module`, which traps once the build directory is gone).
# The `.lproj` directories copied beside it are what — together with
# CFBundleLocalizations — make macOS list Vibe Bar in Language & Region >
# Applications at all. SwiftPM lowercases a locale directory when it builds
# a resource bundle, so the name is restored to the conventional spelling on
# the way in; the lookup matches case-insensitively so both copies answer.
cp -R "$I18N_RESOURCE_BUNDLE" \
    "$APP_DIR/Contents/Resources/vibe-bar-i18n_VibeBarLocalization.bundle"
for lproj in "$(resource_root "$I18N_RESOURCE_BUNDLE")"/*.lproj; do
    [[ -d "$lproj" ]] || continue
    case "$(basename "$lproj")" in
        zh-hans.lproj) canonical="zh-Hans.lproj" ;;
        *)             canonical="$(basename "$lproj")" ;;
    esac
    cp -R "$lproj" "$APP_DIR/Contents/Resources/$canonical"
done
ditto "$SPARKLE_FRAMEWORK_SOURCE" "$SPARKLE_FRAMEWORK"
cp "$ROOT/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
if [[ "${VIBEBAR_REVIEW_BUILD:-0}" == "1" ]]; then
    python3 - "$APP_DIR/Contents/Info.plist" "${VIBEBAR_REVIEW_HOME:-/tmp/vibebar-chat-preview}" "${VIBEBAR_REVIEW_SURFACE:-popover:openAI}" <<'PYREVIEW'
import pathlib, plistlib, sys
info_path = pathlib.Path(sys.argv[1])
review_dir = pathlib.Path(sys.argv[2]).resolve()
if review_dir == pathlib.Path.home() or not (review_dir / "VIBEBAR_DEMO_HOME.txt").is_file():
    raise SystemExit("A review build requires an isolated, marked demo home")
with info_path.open("rb") as file:
    info = plistlib.load(file)
info["CFBundleIdentifier"] = "com.astroqore.VibeBar.ChatReview"
info["CFBundleName"] = "Vibe Bar Chat Review"
info["CFBundleDisplayName"] = "Vibe Bar Chat Review"
info.pop("CFBundleURLTypes", None)
info["LSEnvironment"] = {
    "VIBEBAR_DEMO_HOME": str(review_dir),
    "VIBEBAR_DEMO_SURFACE": sys.argv[3],
    "VIBEBAR_DEMO_BACKDROP": "1",
}
with info_path.open("wb") as file:
    plistlib.dump(info, file)
PYREVIEW
fi

cp "$ROOT/THIRD_PARTY_NOTICES.md" \
    "$APP_DIR/Contents/Resources/THIRD_PARTY_NOTICES.md"
cp -R "$ROOT/Resources/ThirdPartyLicenses" \
    "$APP_DIR/Contents/Resources/ThirdPartyLicenses"
# The sync kernel is linked into the binary and carries its own licence
# (Apache-2.0), so its text ships with the app too.
cp "$ROOT/Sources/VibeBarSyncKit/LICENSE" \
    "$APP_DIR/Contents/Resources/VibeBarSyncKit-LICENSE.txt"

# The app icon. `Resources/AppIcon.icon` is the Icon Composer package — the
# layered Liquid Glass source macOS 26 renders in every appearance (default,
# dark, clear, tinted). A bundle built without an Xcode project has to compile
# it itself: `actool` turns it into `Assets.car`, and the partial Info.plist it
# emits names the icon (`CFBundleIconName`) so the system looks there first.
# Copying the package into the bundle would do nothing.
#
# `Resources/AppIcon.icns` is the flat fallback, rendered from the same
# package by `Scripts/render_app_icon.sh`, for anything that still resolves
# `CFBundleIconFile`. actool writes its own reduced `.icns` (two sizes for a
# 26.0 target) into the compile directory; that directory is scratch, so the
# committed full-size fallback is the one that ships and nothing is copied
# over `Assets.car` afterwards. A missing compiler or an empty result fails
# the build: shipping a bundle with no icon is worse than not shipping.
echo "==> compiling app icon"
ICON_SOURCE="$ROOT/Resources/AppIcon.icon"
ICON_FALLBACK="$ROOT/Resources/AppIcon.icns"
MIN_SYSTEM_VERSION="$(plutil -extract LSMinimumSystemVersion raw -o - "$APP_DIR/Contents/Info.plist")"
if [[ ! -f "$ICON_SOURCE/icon.json" ]]; then
    echo "Layered app icon not found at $ICON_SOURCE" >&2
    exit 1
fi
if [[ ! -f "$ICON_FALLBACK" ]]; then
    echo "Fallback app icon not found at $ICON_FALLBACK (run ./Scripts/render_app_icon.sh)." >&2
    exit 1
fi
if [[ -n "${VIBEBAR_ACTOOL:-}" ]]; then
    ACTOOL="$VIBEBAR_ACTOOL"
elif ! ACTOOL="$(xcrun --find actool 2>/dev/null)"; then
    ACTOOL=""
fi
if [[ -z "$ACTOOL" || ! -x "$ACTOOL" ]]; then
    echo "actool not found${ACTOOL:+ at $ACTOOL}. The app icon is compiled with Xcode's actool;" >&2
    echo "install Xcode 26 or newer and point xcode-select at it." >&2
    exit 1
fi
icon_work="$(mktemp -d)"
mkdir -p "$icon_work/compiled"
if ! "$ACTOOL" "$ICON_SOURCE" \
        --compile "$icon_work/compiled" \
        --app-icon AppIcon \
        --platform macosx \
        --target-device mac \
        --minimum-deployment-target "$MIN_SYSTEM_VERSION" \
        --output-partial-info-plist "$icon_work/partial.plist" \
        --output-format human-readable-text \
        --errors --warnings > "$icon_work/actool.log" 2>&1; then
    echo "actool failed to compile $ICON_SOURCE:" >&2
    cat "$icon_work/actool.log" >&2
    exit 1
fi
if [[ ! -s "$icon_work/compiled/Assets.car" ]] ||
   ! plutil -extract CFBundleIconName raw -o - "$icon_work/partial.plist" >/dev/null 2>&1; then
    echo "actool produced no Assets.car or no CFBundleIconName:" >&2
    cat "$icon_work/actool.log" >&2
    exit 1
fi
cp "$icon_work/compiled/Assets.car" "$APP_DIR/Contents/Resources/Assets.car"
cp "$ICON_FALLBACK" "$APP_DIR/Contents/Resources/AppIcon.icns"
# Merge every key actool emitted (CFBundleIconName, CFBundleIconFile) into the
# bundle's Info.plist, replacing any value of the same name.
python3 - "$APP_DIR/Contents/Info.plist" "$icon_work/partial.plist" <<'PYICON'
import plistlib, sys
info_path, partial_path = sys.argv[1], sys.argv[2]
with open(info_path, "rb") as file:
    info = plistlib.load(file)
with open(partial_path, "rb") as file:
    info.update(plistlib.load(file))
with open(info_path, "wb") as file:
    plistlib.dump(info, file)
PYICON
rm -rf "$icon_work"
icon_work=""
# The same icon checks `Scripts/release_app.sh` applies, run before signing so
# a broken icon fails a local build too, not only a release.
if [[ ! -s "$APP_DIR/Contents/Resources/Assets.car" \
    || ! -s "$APP_DIR/Contents/Resources/AppIcon.icns" ]] \
    || [[ "$(plutil -extract CFBundleIconName raw -o - "$APP_DIR/Contents/Info.plist" 2>/dev/null)" != "AppIcon" ]]; then
    echo "Packaged app icon is incomplete (Assets.car, AppIcon.icns, CFBundleIconName = AppIcon)." >&2
    exit 1
fi

if [[ -d "$ROOT/Resources/ProviderIcons" ]]; then
    cp -R "$ROOT/Resources/ProviderIcons" "$APP_DIR/Contents/Resources/ProviderIcons"
fi
# Ships with the app so the menu-bar self-check can hand the user a command
# that works on an installed copy, with no clone of this repo around.
cp "$ROOT/Scripts/fix_menu_bar_allowlist.py" \
    "$APP_DIR/Contents/Resources/fix_menu_bar_allowlist.py"

PkgInfo="APPL????"
printf '%s' "$PkgInfo" > "$APP_DIR/Contents/PkgInfo"

if [[ ! -f "$(resource_root "$APP_DIR/Contents/Resources/VibeBar_VibeBarCore.bundle")/pricing.json" ]]; then
    echo "Packaged core resource bundle is incomplete." >&2
    exit 1
fi
# The companion skills the app installs into ~/.agents/skills on launch
# (`CompanionSkillCatalog`). A bundle without them installs nothing.
for skill in vibe-bar vibe-bar-memory; do
    if [[ ! -f "$(resource_root "$APP_DIR/Contents/Resources/VibeBar_VibeBarCore.bundle")/CompanionSkills/$skill/SKILL.md" ]]; then
        echo "Packaged core resource bundle is missing the $skill companion skill." >&2
        exit 1
    fi
done
for lang in en zh-Hans; do
    if [[ ! -f "$APP_DIR/Contents/Resources/$lang.lproj/Localizable.strings" ]]; then
        echo "Packaged localization for $lang is missing." >&2
        exit 1
    fi
    if [[ ! -f "$APP_DIR/Contents/Resources/$lang.lproj/Localizable.stringsdict" ]]; then
        echo "Packaged plural rules for $lang are missing." >&2
        exit 1
    fi
done
for license_name in CodexBar SweetCookieKit Sparkle LobeIcons SimpleIcons Zstandard; do
    if [[ ! -f "$APP_DIR/Contents/Resources/ThirdPartyLicenses/$license_name.txt" ]]; then
        echo "Packaged third-party license resources are incomplete." >&2
        exit 1
    fi
done
if [[ ! -f "$APP_DIR/Contents/Resources/THIRD_PARTY_NOTICES.md" ]]; then
    echo "Packaged third-party notices are incomplete." >&2
    exit 1
fi
if [[ ! -f "$APP_DIR/Contents/Resources/VibeBarSyncKit-LICENSE.txt" ]]; then
    echo "Packaged sync kernel licence is missing." >&2
    exit 1
fi

if [[ ! -f "$ENTITLEMENTS" ]]; then
    echo "Entitlements file not found at $ENTITLEMENTS" >&2
    exit 1
fi

SPARKLE_VERSION_DIR="$SPARKLE_FRAMEWORK/Versions/B"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    SPARKLE_SIGN_ARGS=(--force --sign - --options runtime)
else
    SPARKLE_SIGN_ARGS=(--force --sign "$SIGN_IDENTITY" --options runtime --timestamp)
fi

echo "==> signing Sparkle helper components"
codesign "${SPARKLE_SIGN_ARGS[@]}" "$APP_DIR/Contents/MacOS/VibeBarHook"
codesign "${SPARKLE_SIGN_ARGS[@]}" "$SPARKLE_VERSION_DIR/XPCServices/Installer.xpc"
codesign \
    "${SPARKLE_SIGN_ARGS[@]}" \
    --preserve-metadata=entitlements \
    "$SPARKLE_VERSION_DIR/XPCServices/Downloader.xpc"
codesign "${SPARKLE_SIGN_ARGS[@]}" "$SPARKLE_VERSION_DIR/Autoupdate"
codesign "${SPARKLE_SIGN_ARGS[@]}" "$SPARKLE_VERSION_DIR/Updater.app"
codesign "${SPARKLE_SIGN_ARGS[@]}" "$SPARKLE_FRAMEWORK"

if [[ "$SIGN_IDENTITY" == "-" ]]; then
    echo "==> ad-hoc codesign with entitlements"
    codesign --force --sign - --entitlements "$ENTITLEMENTS" "$APP_DIR"
else
    echo "==> Developer ID codesign with hardened runtime"
    codesign \
        --force \
        --options runtime \
        --timestamp \
        --sign "$SIGN_IDENTITY" \
        --entitlements "$ENTITLEMENTS" \
        "$APP_DIR"
fi

codesign --verify --deep --strict "$APP_DIR"
python3 Scripts/check_shared_totals_build.py "$EDITION" "$APP_DIR"
if [[ "$NO_LAUNCH" == 1 ]]; then
    packaging_complete=1
    echo "==> packaged without launching: $APP_DIR"
    exit 0
fi

# Does the packaged app find its own resources?
#
# SwiftPM's generated `Bundle.module` accessor knows two places: a bundle
# beside `Bundle.main.bundleURL`, and the absolute build directory of the
# machine that compiled it. A packaged app has neither — the bundle goes under
# Contents/Resources, because a file outside Contents makes codesign reject the
# app — so any code that reaches `Bundle.module` traps. On the machine that
# built it the second path still exists, which is exactly why this shipped
# once: every local launch resolved through the build directory and only an
# installed copy failed.
#
# So hide that directory and require the app to start without it, with a
# surface rendered so the localized paths are actually exercised. A launch that
# proves nothing is worse than no launch at all.
hook_output="$(printf '{}' | "$APP_DIR/Contents/MacOS/VibeBarHook" --cursor-hook)" || {
    echo "Packaged VibeBarHook exited unsuccessfully" >&2
    exit 1
}
if [[ "$hook_output" != '{}' ]]; then
    echo "Unexpected VibeBarHook response" >&2
    exit 1
fi
echo "==> VibeBarHook smoke passed"

smoke_home="$(mktemp -d)"
mkdir -p "$smoke_home/.vibebar"
: > "$smoke_home/VIBEBAR_DEMO_HOME.txt"
mv "$CORE_RESOURCE_BUNDLE" "$CORE_RESOURCE_BUNDLE.packaging-smoke"
mv "$I18N_RESOURCE_BUNDLE" "$I18N_RESOURCE_BUNDLE.packaging-smoke"

VIBEBAR_DEMO_HOME="$smoke_home" \
VIBEBAR_DEMO_SURFACE=popover \
    "$APP_DIR/Contents/MacOS/VibeBar" > "$smoke_home/launch.log" 2>&1 &
smoke_pid=$!
sleep 10
if kill -0 "$smoke_pid" 2>/dev/null; then
    kill "$smoke_pid" 2>/dev/null || true
    wait "$smoke_pid" 2>/dev/null || true
else
    echo "Packaged app did not survive a launch without the build directory:" >&2
    sed -n '1,10p' "$smoke_home/launch.log" >&2
    exit 1
fi
restore_core_bundle
rm -rf "$smoke_home"
smoke_home=""
packaging_complete=1

echo "==> done: $APP_DIR"
echo "Run with: open \"$APP_DIR\""
