"""Inspect the compiled availability policy without launching either executable."""
import argparse
import pathlib
import plistlib

parser = argparse.ArgumentParser()
parser.add_argument("edition", choices=("standard", "trial"))
parser.add_argument("app", type=pathlib.Path)
args = parser.parse_args()
contents = args.app / "Contents"
info = plistlib.loads((contents / "Info.plist").read_bytes())
if info["CFBundleIdentifier"] != "com.astroqore.VibeBar":
    parser.error("Unexpected bundle identifier")
binary = (contents / "MacOS" / "VibeBar").read_bytes()
markers = {name for name in ("standard", "trial")
           if ("VibeBar.SharedTotals.Build." + name).encode() in binary}
if markers != {args.edition}:
    parser.error(f"Unexpected or missing compiled policy: {sorted(markers)}")
print(f"Verified compiled shared totals policy: {args.edition}")
