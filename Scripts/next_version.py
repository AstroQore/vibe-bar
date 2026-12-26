#!/usr/bin/env python3
"""Plan the next Vibe Bar release or check the version being packaged."""

import argparse
import datetime as dt
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from zoneinfo import ZoneInfo

PLIST = Path(__file__).resolve().parents[1] / "Resources/Info.plist"
REPO = "repos/AstroQore/vibe-bar"
CALVER = re.compile(r"[0-9]{2}\.(0[1-9]|1[0-2])(0[1-9]|[12][0-9]|3[01])\.[1-9][0-9]*")
TAG = re.compile(r"v([0-9]+\.[0-9]+\.[0-9]+)(?:-dev\.([0-9]+))?")


def api(*args):
    return subprocess.check_output(["gh", "api", *args])


def published_tags():
    # Bare Git refs also include abandoned drafts and the tag that triggered CI.
    # Use GraphQL for freshness, as in publish-update-feed.yml.
    query = """
    query($endCursor: String) {
      repository(owner: "AstroQore", name: "vibe-bar") {
        releases(first: 100, after: $endCursor) {
          nodes { tagName isDraft }
          pageInfo { hasNextPage endCursor }
        }
      }
    }
    """
    result = api(
        "graphql", "--paginate", "-f", "query=" + query, "--jq",
        ".data.repository.releases.nodes[] | select(.isDraft == false) | .tagName",
    )
    tags = result.decode().splitlines()
    if not any(TAG.fullmatch(tag) for tag in tags):
        raise ValueError("No published Vibe Bar releases found, refusing to reset numbering")
    return tags


def main_build(tag):
    data = api(f"{REPO}/contents/Resources/Info.plist?ref={tag}",
               "-H", "Accept: application/vnd.github.raw+json")
    info = plistlib.loads(data)
    if "v" + info["CFBundleShortVersionString"] != tag:
        raise ValueError(f"{tag} disagrees with its Info.plist")
    return int(info["CFBundleVersion"])


def numbers(version):
    return tuple(map(int, version.split(".")))


def next_release(tags, today):
    latest = (0, 0, 0)
    main = None
    build = 128  # Last SemVer build, including installations outside the feed.
    for tag in tags:
        match = TAG.fullmatch(tag)
        if not match:
            continue
        version, dev_build = match.groups()
        latest = max(latest, numbers(version))
        if dev_build:
            build = max(build, int(dev_build))
        elif main is None or numbers(version) > numbers(main[1:]):
            main = tag
    if main:
        build = max(build, main_build(main))

    prefix = today.strftime("%y.%m%d")
    day = numbers(prefix)
    if day < latest[:2]:
        raise ValueError("Published version is ahead of the requested release date")
    serial = latest[2] + 1 if day == latest[:2] else 1
    return f"{prefix}.{serial}", str(build + 1)


def check(version, build, tags, today):
    if not CALVER.fullmatch(version):
        raise ValueError(f"Invalid CalVer {version}, expected YY.MMDD.R")
    year, mmdd, _ = numbers(version)
    day = dt.date(2000 + year, mmdd // 100, mmdd % 100)
    if day > today:
        raise ValueError(f"Future date {day} in Asia/Shanghai")
    expected, minimum = next_release(tags, day)
    if version != expected:
        raise ValueError(f"Expected next published version {expected}, got {version}")
    if not re.fullmatch("[1-9][0-9]*", build) or int(build) < int(minimum):
        raise ValueError(f"Expected integer build >= {minimum}, got {build}")


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--apply", action="store_true", help="update Resources/Info.plist")
    mode.add_argument("--check", action="store_true", help="validate Resources/Info.plist")
    args = parser.parse_args()
    today = dt.datetime.now(ZoneInfo("Asia/Shanghai")).date()
    tags = published_tags()
    if args.check:
        info = plistlib.loads(PLIST.read_bytes())
        version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
        check(version, build, tags, today)
    else:
        version, build = next_release(tags, today)
        if args.apply:
            info = plistlib.loads(PLIST.read_bytes())
            info.update(CFBundleShortVersionString=version, CFBundleVersion=build)
            with tempfile.TemporaryDirectory(dir=PLIST.parent) as directory:
                updated = Path(directory) / PLIST.name
                updated.write_bytes(plistlib.dumps(info, sort_keys=False))
                updated.replace(PLIST)
    print(f"CFBundleShortVersionString={version}\nCFBundleVersion={build}")


if __name__ == "__main__":
    try:
        run()
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError,
            plistlib.InvalidFileException) as error:
        sys.exit(f"Release version check failed: {error}")
