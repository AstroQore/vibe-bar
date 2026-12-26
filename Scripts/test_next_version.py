"""Offline release checks. No tags, signing keys or network required."""

import datetime as dt
import os
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import next_version as versions


class ReleaseTests(unittest.TestCase):
    @patch("next_version.api", return_value=b"")
    def test_missing_history_blocks_release(self, _api):
        with self.assertRaises(ValueError):
            versions.published_tags()

    @patch("next_version.published_tags", return_value=["v1.12.1-dev.128"])
    def test_apply_is_repeatable(self, _tags):
        with tempfile.TemporaryDirectory() as directory:
            plist = Path(directory) / "Info.plist"
            plist.write_bytes(plistlib.dumps({"keep": True}))
            with patch.object(versions, "PLIST", plist), patch("sys.argv", ["next_version.py", "--apply"]):
                versions.run()
                first = plist.read_bytes()
                versions.run()
                self.assertEqual(plist.read_bytes(), first)
                info = plistlib.loads(first)
                self.assertTrue(info["keep"])
                self.assertEqual(info["CFBundleVersion"], "129")
                self.assertRegex(info["CFBundleShortVersionString"], versions.CALVER)

    def test_transition_and_calendar(self):
        next_release = versions.next_release
        self.assertEqual(next_release(["v1.12.1-dev.128"], dt.date(2027, 1, 5)),
                         ("27.0105.1", "129"))
        self.assertEqual(next_release(["v26.1231.9-dev.141"], dt.date(2027, 1, 1)),
                         ("27.0101.1", "142"))
        versions.check("28.0229.1", "129", [], dt.date(2028, 3, 1))

    @patch("next_version.main_build", return_value=140)
    def test_numeric_order_across_channels(self, lookup):
        tags = ["v26.1226.10", "v26.1226.9-dev.139", "v1.12.0"]
        today = dt.date(2026, 12, 26)
        self.assertEqual(versions.next_release(tags, today), ("26.1226.11", "141"))
        lookup.assert_called_once_with("v26.1226.10")
        for version, build in [("26.1226.11", "140"), ("26.1226.12", "141"),
                               ("26.1225.1", "141"), ("26.1226.11", "141.1")]:
            with self.assertRaises(ValueError):
                versions.check(version, build, tags, today)

    def test_invalid_dates_and_format(self):
        for version in ["1.12.1", "26.105.1", "26.0229.1", "26.1301.1",
                        "26.0105.0", "26.0105.01", "26.0105.1-dev.129"]:
            with self.subTest(version=version), self.assertRaises(ValueError):
                versions.check(version, "129", [], dt.date(2026, 12, 26))

    def test_release_script(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scripts = root / "Scripts"
            scripts.mkdir()
            for name in ["release_app.sh", "next_version.py"]:
                shutil.copy(versions.PLIST.parents[1] / "Scripts" / name, scripts)
            plist = root / "Resources/Info.plist"
            plist.parent.mkdir()
            gh = scripts / "gh"
            gh.write_text('#!/bin/sh\ntest "$2" = graphql || exit 2\necho v26.0105.1-dev.129\n')
            gh.chmod(0o755)
            env = dict(os.environ, PATH=f"{scripts}:{os.environ['PATH']}")

            def rehearse(version, channel, tag, expected):
                plist.write_bytes(plistlib.dumps(dict(CFBundleShortVersionString=version,
                                                      CFBundleVersion="130")))
                result = subprocess.run([scripts / "release_app.sh", "--check-only",
                                         "--channel", channel, tag], env=env,
                                        capture_output=True, text=True)
                output = (result.stdout + result.stderr).strip()
                print(tag, channel, output.splitlines()[-1])
                self.assertIn(expected, output)
                self.assertEqual(result.returncode == 0, expected == "Validated")

            rehearse("26.0105.2", "main", "v26.0105.2", "Validated")
            rehearse("26.0105.2", "dev", "v26.0105.2-dev.130", "Validated")
            rehearse("26.105.2", "main", "v26.105.2", "Invalid CalVer")
            rehearse("26.0105.1", "main", "v26.0105.1", "Expected next")
            rehearse("99.1231.1", "main", "v99.1231.1", "Future date")
            rehearse("26.0105.2", "dev", "v26.0105.2-dev.129", "does not match")
            rehearse("26.0105.2", "main", "v26.0105.2-dev.130", "does not match")


if __name__ == "__main__":
    unittest.main()
