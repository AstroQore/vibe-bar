#!/usr/bin/env bash
# Regenerate the flat copies of the app icon from its layered source.
#
# Usage: ./Scripts/render_app_icon.sh
#
# Source:  Resources/AppIcon.icon   (Icon Composer package — the one artwork)
# Writes:  Resources/AppIcon.icns   (fallback for lookups that predate
#                                     Assets.car: CFBundleIconFile, old tools)
#          Resources/AppIcon.png    (1024 px Default appearance, shown by the
#                                     READMEs)
#
# The build never runs this: `build_app.sh` compiles the layered package with
# `actool` on every build and only copies the committed `.icns` beside it.
# Run it after changing `Resources/AppIcon.icon` and commit all three together.
#
# Needs Xcode 26 or newer. The renderer is Icon Composer's own `ictool`
# (inside Icon Composer.app); `Contents/Developer/usr/bin/ictool` is a
# different tool that does not export images.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="$ROOT/Resources/AppIcon.icon"
DEVELOPER_DIR="$(xcode-select -p)"
ICTOOL="${VIBEBAR_ICTOOL:-$DEVELOPER_DIR/../Applications/Icon Composer.app/Contents/Executables/ictool}"

if [[ ! -f "$SOURCE/icon.json" ]]; then
    echo "Layered icon source not found at $SOURCE" >&2
    exit 1
fi
if [[ ! -x "$ICTOOL" ]]; then
    echo "Icon Composer's ictool not found at $ICTOOL (needs Xcode 26+; set VIBEBAR_ICTOOL to override)." >&2
    exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
iconset="$work/AppIcon.iconset"
mkdir -p "$iconset"

render() { # <pixels> <output>
    "$ICTOOL" "$SOURCE" --export-image --output-file "$2" \
        --platform macOS --rendition Default \
        --width "$1" --height "$1" --scale 1 --design-generation 26 >/dev/null
    [[ -s "$2" ]] || { echo "ictool produced no image for $1 px" >&2; exit 1; }
}

for points in 16 32 128 256 512; do
    render "$points" "$iconset/icon_${points}x${points}.png"
    render "$((points * 2))" "$iconset/icon_${points}x${points}@2x.png"
done

iconutil -c icns "$iconset" -o "$ROOT/Resources/AppIcon.icns"
cp "$iconset/icon_512x512@2x.png" "$ROOT/Resources/AppIcon.png"

echo "==> wrote Resources/AppIcon.icns and Resources/AppIcon.png from Resources/AppIcon.icon"
