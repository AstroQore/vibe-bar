#!/usr/bin/env python3
"""Build a demo home for Vibe Bar's demo mode.

Vibe Bar's README screenshots come from the real app pointed at a synthetic
home directory (``VIBEBAR_DEMO_HOME``, see ``DemoMode.swift``). This script
builds that directory from a maintainer's live ``~/.vibebar`` store:

* Quota caches, reset-cycle history, fill and forecast timelines, cost
  snapshots, cost history, the per-request usage ledger, cached provider
  status, the pricing catalogs and the page layout are **copied**, so the
  numbers on screen are real usage rather than invented curves.
* Everything that identifies the maintainer is **replaced**: the OpenAI
  account id that keys the Codex quota becomes ``demo-codex``; remote
  machine aliases, workspace and device ids are rewritten; no credential,
  cookie, Keychain item, session transcript or ``/Users/<name>`` path is
  copied. Request ids are rehashed and project paths are replaced with
  fabricated ``/Users/example/Code`` directories.
* Agent sessions and a library of skills are **fabricated**: a dozen
  sessions across Claude Code, Claude Cowork, Codex, ChatGPT Work, Grok
  Build, Muse Code, Devin and Mistral Vibe under ``/Users/example/Code``,
  and two dozen public skills linked into every managed harness directory,
  and a set of MCP servers in the agents' own config files (stdio and HTTP,
  shared and differing, one unreadable file, one plugin-provided server).
* A memory vault is **fabricated** and bound: an Obsidian registry entry
  and a format 2 vault under ``Documents/Memory Vault`` with a dozen hubs
  and their notes, a segregated ``company`` domain of placeholder notes and
  cold ``archive/`` and ``agents/`` folders, for the Workbench's Memory page.
  ``--memory-only`` builds just that (and a minimal settings file) without
  reading any source store.
* Devin's and Mistral Vibe's quota caches, cost snapshots and cached
  status pages (and Muse Code's status, and Muse's quota) are fabricated when the source store
  has none yet, so their pages have something to show before the
  maintainer's own app has refreshed them once.

The output is a throwaway: it is written to ``/tmp/vibebar-demo-home`` by
default (short, because the MCP socket path inside it has a 104-byte limit)
and is not meant to be committed. Run it again right before capturing — the quota
countdowns and "updated N minutes ago" labels are relative to now.

Usage::

    ./Scripts/demo_home.py                      # ~ → /tmp/vibebar-demo-home
    ./Scripts/demo_home.py --output ~/demo      # elsewhere
    VIBEBAR_DEMO_HOME=/tmp/vibebar-demo-home ".build/Vibe Bar.app/Contents/MacOS/VibeBar"

Requires only the Python 3 that ships with Xcode's command line tools.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import random
import shutil
import sqlite3
import sys
import urllib.parse
import uuid
from pathlib import Path

# Foundation's `Date` encodes as seconds since 2001-01-01 00:00:00 UTC.
REFERENCE_EPOCH = dt.datetime(2001, 1, 1, tzinfo=dt.timezone.utc).timestamp()

DEMO_CODEX_ACCOUNT_ID = "demo-codex"
EXAMPLE_HOME = "/Users/example"
# Written into every demo home; its presence is what allows a rebuild to
# delete the tree.
MARKER_FILE = "VIBEBAR_DEMO_HOME.txt"

# Primary-account ids `AccountStore` can produce. The Codex id is the one
# exception — it is the OpenAI account UUID — and is discovered from the
# timelines instead.
FIXED_PRIMARY_IDS = {
    "oauth-claude": ("claude", "Claude OAuth", "oauthCLI"),
    "cli-claude": ("claude", "Claude Code", "cliDetected"),
    "web-claude": ("claude", "Claude Web", "webCookie"),
    "web-gemini": ("gemini", "Gemini Web", "webCookie"),
    "local-antigravity": ("antigravity", "Antigravity", "localProbe"),
    "web-antigravity": ("antigravity", "Antigravity Web", "webCookie"),
    "oauth-grok": ("grok", "Grok OAuth", "oauthCLI"),
    "web-grok": ("grok", "Grok Web", "webCookie"),
    "misc-cursor": ("cursor", "Cursor", "cliDetected"),
    "web-chatgpt-chat": ("chatgptChat", "ChatGPT Chat", "webCookie"),
    "oauth-muse": ("muse", "Muse Code", "oauthCLI"),
    "local-devin": ("devin", "Devin", "cliDetected"),
    "misc-mistralVibe": ("mistralVibe", "Mistral Vibe", "browserCookie"),
    "misc-museAgent": ("museAgent", "Muse", "browserCookie"),
}
# Always-present dedicated accounts whose id borrows the misc prefix; unlike
# `misc-cursor` they are not derived from a settings instance, so a demo home
# has to declare them.
DEDICATED_MISC_IDS = {"misc-mistralVibe", "misc-museAgent"}
CODEX_SOURCES = {"oauth-codex": "oauthCLI", "web-codex": "webCookie", "cli-codex": "cliDetected"}


def log(message: str) -> None:
    print(f"demo-home: {message}")


def fail(message: str) -> None:
    print(f"demo-home: {message}", file=sys.stderr)
    sys.exit(1)


def quota_cache_name(account_id: str) -> str:
    digest = hashlib.sha256(account_id.encode("utf-8")).hexdigest()
    return f"quota-v1-{digest}.json"


def ref_seconds(when: dt.datetime) -> float:
    return when.timestamp() - REFERENCE_EPOCH


def iso(when: dt.datetime) -> str:
    return when.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.") + f"{when.microsecond // 1000:03d}Z"


def stable_uuid(seed: str) -> str:
    return str(uuid.uuid5(uuid.NAMESPACE_URL, "vibebar-demo:" + seed))


def write_json(path: Path, value: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2, sort_keys=True) + "\n")


def read_json(path: Path) -> object:
    return json.loads(path.read_text())


def skill_directory_hash(directory: Path) -> str:
    """Mirror of `SkillDirectoryHasher.hash` for the registry's contentHash."""
    entries: list[tuple[str, Path]] = []

    def collect(current: Path, relative: str) -> None:
        for name in sorted(os.listdir(current)):
            if name.startswith("."):
                continue
            child = current / name
            rel = name if not relative else f"{relative}/{name}"
            if child.is_symlink() or child.is_file():
                entries.append((rel, child))
            elif child.is_dir():
                collect(child, rel)

    collect(directory, "")
    entries.sort(key=lambda entry: entry[0].encode("utf-8"))
    hasher = hashlib.sha256()
    for rel, child in entries:
        hasher.update(rel.encode("utf-8"))
        hasher.update(b"\0")
        if child.is_symlink():
            hasher.update(os.readlink(child).encode("utf-8"))
        else:
            hasher.update(child.read_bytes())
        hasher.update(b"\0")
    return hasher.hexdigest()


# ---------------------------------------------------------------------------
# Live store → demo store
# ---------------------------------------------------------------------------


class Builder:
    def __init__(self, source_home: Path, output_home: Path, days: int, now: dt.datetime, seed: int, fresh_days: int = 7):
        self.fresh_days = fresh_days
        self.source_home = source_home
        self.source = source_home / ".vibebar"
        self.output_home = output_home
        self.output = output_home / ".vibebar"
        self.days = days
        self.now = now
        self.random = random.Random(seed)
        self.codex_account_id: str | None = None
        self.codex_source = "oauthCLI"
        self.account_ids: dict[str, str] = {}  # live id → demo id
        self.remote_id_map: dict[str, str] = {}  # lower-cased live uuid → demo uuid
        self.machine_aliases: dict[str, str] = {}
        self.report: list[str] = []

    # -- discovery -----------------------------------------------------------

    def discover_accounts(self) -> None:
        quotas = self.source / "quotas"
        present = {p.name for p in quotas.glob("quota-v1-*.json")} if quotas.is_dir() else set()

        # Codex: the account UUID appears as `accountId` on every codex point.
        for name in ("fill_timeline.json", "forecast_timeline.json", "subscription_history.json"):
            path = self.source / name
            if not path.is_file():
                continue
            data = read_json(path)
            rows = data.get("points") or data.get("samples") or []
            for row in rows:
                if row.get("tool") == "codex" and row.get("accountId"):
                    candidate = str(row["accountId"])
                    if candidate in CODEX_SOURCES:
                        self.codex_source = CODEX_SOURCES[candidate]
                    if quota_cache_name(candidate) in present:
                        self.codex_account_id = candidate
                        break
            if self.codex_account_id:
                break

        if self.codex_account_id:
            self.account_ids[self.codex_account_id] = DEMO_CODEX_ACCOUNT_ID
        for fixed in CODEX_SOURCES:
            if quota_cache_name(fixed) in present and not self.codex_account_id:
                self.codex_account_id = fixed
                self.codex_source = CODEX_SOURCES[fixed]
                self.account_ids[fixed] = DEMO_CODEX_ACCOUNT_ID
        for account_id in FIXED_PRIMARY_IDS:
            if quota_cache_name(account_id) in present:
                self.account_ids[account_id] = account_id

        settings = read_json(self.source / "settings.json")
        for instance in settings.get("miscProviderInstances", []):
            account_id = f"misc-{instance['id']}"
            if quota_cache_name(account_id) in present:
                self.account_ids[account_id] = account_id

        if not self.account_ids:
            fail("no quota caches found under the source store; nothing to build a demo from")
        self.report.append(f"{len(self.account_ids)} accounts carried over")

    # -- helpers ---------------------------------------------------------------

    def rewrite_text(self, text: str) -> str:
        """Apply every identifier substitution to a JSON text blob."""
        for live, demo in self.account_ids.items():
            if live != demo:
                text = text.replace(live, demo)
        for live, demo in self.remote_id_map.items():
            text = text.replace(live, demo).replace(live.upper(), demo.upper())
        for live, demo in self.machine_aliases.items():
            text = text.replace(f'"{live}"', f'"{demo}"')
        return text

    def copy_json(self, name: str, required: bool = False) -> None:
        src = self.source / name
        if not src.is_file():
            if required:
                fail(f"missing {src}")
            return
        dst = self.output / name
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_text(self.rewrite_text(src.read_text()))

    def copy_tree_json(self, name: str) -> None:
        src = self.source / name
        if not src.is_dir():
            return
        for path in sorted(src.glob("*.json")):
            dst = self.output / name / path.name
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_text(self.rewrite_text(path.read_text()))

    # -- pieces ----------------------------------------------------------------

    def build_quota_caches(self) -> None:
        for live, demo in self.account_ids.items():
            src = self.source / "quotas" / quota_cache_name(live)
            dst = self.output / "quotas" / quota_cache_name(demo)
            dst.parent.mkdir(parents=True, exist_ok=True)
            # Public captures must not expose a maintainer's wallet.
            payload = json.loads(self.rewrite_text(src.read_text()))
            (payload.get("quota") or payload).pop("subscriptionCredits", None)
            write_json(dst, payload)
        self.fabricate_new_provider_quotas()
        self.fabricate_codex_usage_breakdown()

    def fabricate_new_provider_quotas(self) -> None:
        """Devin, Mistral Vibe and Muse caches, shaped as their adapters write
        them, for a source store that has not refreshed those providers yet."""
        day, week = 86_400, 604_800
        fabricated = {
            "local-devin": {
                "tool": "devin",
                "plan": "Pro",
                "buckets": [
                    {"id": "daily", "title": "Daily", "shortLabel": "Daily", "usedPercent": 38,
                     "rawWindowSeconds": day, "resetAt": ref_seconds(self.now + dt.timedelta(hours=9, minutes=12))},
                    {"id": "weekly", "title": "Weekly", "shortLabel": "Weekly", "usedPercent": 21,
                     "rawWindowSeconds": week, "resetAt": ref_seconds(self.now + dt.timedelta(days=4, hours=3))},
                ],
            },
            "misc-mistralVibe": {
                "tool": "mistralVibe",
                "plan": "Pro",
                "buckets": [
                    {"id": "monthly", "title": "Monthly", "shortLabel": "Monthly", "usedPercent": 17,
                     "rawWindowSeconds": 30 * day, "resetAt": ref_seconds(self.now + dt.timedelta(days=13, hours=6))},
                ],
            },
            "misc-museAgent": {
                "tool": "museAgent",
                "plan": "Free",
                "buckets": [
                    {"id": "weekly", "title": "Weekly", "shortLabel": "Weekly", "usedPercent": 23,
                     "rawWindowSeconds": week, "resetAt": ref_seconds(self.now + dt.timedelta(days=3, hours=7))},
                ],
            },
        }
        made = []
        for account_id, quota in fabricated.items():
            if account_id in self.account_ids:
                continue
            quota["queriedAt"] = ref_seconds(self.now - dt.timedelta(minutes=4))
            write_json(self.output / "quotas" / quota_cache_name(account_id), quota)
            self.account_ids[account_id] = account_id
            made.append(quota["tool"])
        if made:
            self.report.append("fabricated quotas: " + ", ".join(made))

    # Shares of the Codex usage split chatgpt.com's Usage › Analytics reports,
    # as `CodexUsageBreakdownSummarizer` folds them (feature, surface, model).
    CODEX_BREAKDOWN = {
        "features": [("Chats", ["user"], 0.58), ("Subagents", ["subagent"], 0.21),
                     ("Automations", ["automation"], 0.09), ("GitHub code review", ["codex_web_code_review"], 0.07),
                     ("Other", ["thread_title", "memory_consolidation"], 0.05)],
        "surfaces": [("Desktop app", ["desktop_app"], 0.52), ("CLI", ["cli"], 0.27),
                     ("IDE extensions", ["vscode"], 0.12), ("GitHub code review", ["github_code_review"], 0.09)],
        "models": [("gpt-5.5", ["gpt-5.5/standard"], 0.71), ("gpt-5.5 · fast", ["gpt-5.5/fast"], 0.18),
                   ("gpt-5.5-mini", ["gpt-5.5-mini/standard"], 0.11)],
    }

    def fabricate_codex_usage_breakdown(self) -> None:
        """Give the demo ChatGPT Agentic account the daily usage split the
        quota adapter attaches (`AccountQuota.usageBreakdown`) and the surface
        shares it puts on the weekly bucket, for a source store that has none."""
        path = self.output / "quotas" / quota_cache_name(DEMO_CODEX_ACCOUNT_ID)
        if not path.is_file():
            return
        quota = read_json(path)
        inner = quota.get("quota") or quota
        if inner.get("usageBreakdown"):
            return
        weekly = next((b for b in inner.get("buckets", []) if b.get("id") == "weekly"), None)
        today = self.now.astimezone(dt.timezone.utc).date()

        def rows(kind: str, total: float) -> list[dict]:
            return [{"label": label, "value": round(total * share, 2), "fraction": share, "members": members}
                    for label, members, share in self.CODEX_BREAKDOWN[kind]]

        def period(kind: str, first: dt.date, total: float, credits: float, **extra: object) -> dict:
            value = {"kind": kind, "firstDay": first.isoformat(), "lastDay": today.isoformat(),
                     "dayCount": (today - first).days + 1, "total": total,
                     "features": rows("features", total), "surfaces": rows("surfaces", total),
                     "models": rows("models", credits), "modelUnits": "credits"}
            value.update(extra)
            return value

        breakdown = {
            "units": "percent",
            "fetchedAt": ref_seconds(self.now - dt.timedelta(minutes=6)),
            "isStale": False,
            "last7Days": period("lastDays", today - dt.timedelta(days=6), 61.0, 4200.0),
            "last30Days": period("lastDays", today - dt.timedelta(days=29), 214.0, 15100.0),
        }
        if weekly and weekly.get("resetAt") is not None and weekly.get("rawWindowSeconds") and not weekly.get("notStarted"):
            start_ref = float(weekly["resetAt"]) - float(weekly["rawWindowSeconds"])
            start = dt.datetime.fromtimestamp(start_ref + REFERENCE_EPOCH, dt.timezone.utc)
            if start <= self.now:
                used = float(weekly.get("usedPercent", 0))
                breakdown["currentWindow"] = period("currentWindow", start.date(), max(used, 1.0), 3800.0,
                                                    bucketId="weekly", windowStart=start_ref)
                if used > 0:
                    weekly["shares"] = [{"label": label, "usedPercent": round(used * share, 3)}
                                        for label, _, share in self.CODEX_BREAKDOWN["surfaces"]]
        inner["usageBreakdown"] = breakdown
        write_json(path, quota)
        self.report.append("fabricated Codex usage breakdown")

    def build_timelines(self) -> None:
        cutoff = ref_seconds(self.now - dt.timedelta(days=self.days))
        for name, key, stamp in (
            ("fill_timeline.json", "points", "sampledAt"),
            ("forecast_timeline.json", "points", "sampledAt"),
            ("subscription_history.json", "samples", "lastSeenAt"),
        ):
            src = self.source / name
            if not src.is_file():
                continue
            data = json.loads(self.rewrite_text(src.read_text()))
            rows = data.get(key, [])
            kept = [
                row
                for row in rows
                if row.get("accountId") in self.account_ids.values()
                and float(row.get(stamp, 0)) >= cutoff
            ]
            data[key] = kept
            write_json(self.output / name, data)
            self.report.append(f"{name}: {len(kept)}/{len(rows)} rows")

    def build_ledger(self) -> None:
        src = self.source / "usage_events.sqlite3"
        if not src.is_file():
            return
        dst = self.output / "usage_events.sqlite3"
        cutoff_day = (self.now - dt.timedelta(days=self.days)).strftime("%Y-%m-%d")
        # VACUUM INTO takes a consistent snapshot of a live database, WAL
        # included, without touching the source.
        with sqlite3.connect(f"file:{src}?mode=ro", uri=True) as live:
            live.execute("VACUUM INTO ?", (str(dst),))
        with sqlite3.connect(dst) as demo:
            before = demo.execute("SELECT COUNT(*) FROM usage_events").fetchone()[0]
            demo.execute("DELETE FROM usage_events WHERE day < ?", (cutoff_day,))
            tables = {row[0] for row in demo.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            if "usage_daily_rollups" in tables:
                demo.execute("DELETE FROM usage_daily_rollups WHERE day < ?", (cutoff_day,))
            if "ingested_files" in tables:
                # Keys of files the demo home does not have; a rescan never
                # runs in demo mode, so the table is dead weight.
                demo.execute("DELETE FROM ingested_files")
            columns = {row[1] for row in demo.execute("PRAGMA table_info(usage_events)")}
            if "project" not in columns:
                # A demo may be generated before the maintainer has launched a
                # schema-v4 build. Upgrade the copied, throwaway ledger here so
                # the new app does not drop it on open, and assign synthetic
                # projects to make the Overview chart reviewable immediately.
                demo.execute("ALTER TABLE usage_events ADD COLUMN project TEXT")
                replacements = list(PROJECTS.values())
                for index, project in enumerate(replacements):
                    demo.execute(
                        "UPDATE usage_events SET project = ? WHERE ABS(id) % ? = ?",
                        (project, len(replacements), index),
                    )
                if "ledger_meta" in tables:
                    demo.execute(
                        "INSERT INTO ledger_meta(key, value) VALUES('schema_version', '4') "
                        "ON CONFLICT(key) DO UPDATE SET value = excluded.value"
                    )
            # Request-level identifiers are the maintainer's real session,
            # message and request ids. The ledger only ever compares them, so
            # a keyed hash keeps every join and uniqueness constraint intact
            # while saying nothing about the originals. `source_key` is
            # already a privacy hash. Project paths are user-visible local
            # directories in schema v4+, so replace those with the same
            # fabricated `/Users/example/Code/...` roots the Sessions fixture
            # uses before the database can reach a screenshot.
            self._scrub_ledger_identifiers(demo)
            demo.commit()
            after = demo.execute("SELECT COUNT(*) FROM usage_events").fetchone()[0]
            demo.execute("VACUUM")
        self.report.append(f"usage ledger: {after}/{before} requests, identifiers rehashed")

    def _scrub_ledger_identifiers(self, demo: sqlite3.Connection) -> None:
        salt = stable_uuid("ledger-salt").encode("utf-8")

        def rehash(value: str | None, prefix: str = "", keep_uuid_shape: bool = False) -> str | None:
            if value is None:
                return None
            digest = hashlib.sha256(salt + value.encode("utf-8")).hexdigest()
            if keep_uuid_shape:
                return str(uuid.UUID(digest[:32]))
            return prefix + digest[:24]

        rows = demo.execute(
            "SELECT id, session_id, message_id, request_id, dedupe_key FROM usage_events"
        ).fetchall()
        demo.executemany(
            "UPDATE usage_events SET session_id = ?, message_id = ?, request_id = ?, dedupe_key = ? WHERE id = ?",
            [
                (
                    rehash(session_id, keep_uuid_shape=True),
                    rehash(message_id, "msg_"),
                    rehash(request_id, "req_"),
                    rehash(dedupe_key, "cm-demo-"),
                    row_id,
                )
                for row_id, session_id, message_id, request_id, dedupe_key in rows
            ],
        )

        columns = {row[1] for row in demo.execute("PRAGMA table_info(usage_events)")}
        if "project" in columns:
            projects = [
                row[0]
                for row in demo.execute(
                    "SELECT DISTINCT project FROM usage_events "
                    "WHERE project IS NOT NULL AND TRIM(project) <> '' ORDER BY project"
                )
            ]
            replacements = list(PROJECTS.values())
            demo.executemany(
                "UPDATE usage_events SET project = ? WHERE project = ?",
                [
                    (replacements[index % len(replacements)], project)
                    for index, project in enumerate(projects)
                ],
            )

    def build_remote(self) -> None:
        config_src = self.source / "remote_core.json"
        ledger_src = self.source / "remote_usage.sqlite3"
        if not config_src.is_file() or not ledger_src.is_file():
            return
        config = read_json(config_src)
        live_workspace = str(config["workspace_id"]).lower()
        live_core = str(config["core_device_id"]).lower()
        self.remote_id_map[live_workspace] = stable_uuid("workspace")
        self.remote_id_map[live_core] = stable_uuid("core")
        names = iter(["builder-01", "gpu-box", "staging-runner", "lab-mini"])
        for producer in sorted(config.get("probe_signing_public_keys", {})):
            self.remote_id_map[producer.lower()] = stable_uuid("probe:" + producer.lower())

        ledger_dst = self.output / "remote_usage.sqlite3"
        with sqlite3.connect(f"file:{ledger_src}?mode=ro", uri=True) as live:
            live.execute("VACUUM INTO ?", (str(ledger_dst),))
        with sqlite3.connect(ledger_dst) as demo:
            for (producer, alias) in demo.execute("SELECT producer_id, alias FROM remote_machines ORDER BY alias"):
                self.machine_aliases[alias] = next(names, f"probe-{alias[:2]}")
                self.remote_id_map.setdefault(str(producer).lower(), stable_uuid("probe:" + str(producer).lower()))
            for live_alias, demo_alias in self.machine_aliases.items():
                demo.execute("UPDATE remote_machines SET alias = ? WHERE alias = ?", (demo_alias, live_alias))
            columns = {
                "remote_machines": ("workspace_id", "producer_id"),
                "remote_source_generations": ("workspace_id", "producer_id"),
                "remote_usage_facts": ("workspace_id", "producer_id"),
                "remote_imported_batches": ("workspace_id", "producer_id"),
                "remote_sync_state": ("workspace_id", "core_device_id"),
            }
            existing = {row[0] for row in demo.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            for table, cols in columns.items():
                if table not in existing:
                    continue
                for col in cols:
                    for live_id, demo_id in self.remote_id_map.items():
                        demo.execute(
                            f"UPDATE {table} SET {col} = ? WHERE lower({col}) = ?", (demo_id, live_id)
                        )
            if "remote_sync_state" in existing:
                demo.execute("UPDATE remote_sync_state SET relay_cursor = NULL, last_error_code = NULL")
            demo.commit()
            demo.execute("VACUUM")

        # The relay URL is public documentation; the public keys are public
        # keys; every id is rewritten.
        rewritten = json.loads(self.rewrite_text(json.dumps(config)))
        write_json(self.output / "remote_core.json", rewritten)
        self.report.append(f"remote machines: {', '.join(self.machine_aliases.values())}")

    def build_settings(self) -> None:
        settings = json.loads(self.rewrite_text((self.source / "settings.json").read_text()))
        settings["launchAtLogin"] = False
        settings["mockEnabled"] = False
        settings["updateChannel"] = "main"
        settings["sessionBodyIndexingEnabled"] = True
        settings["menuBarBlockAlertSuppressed"] = False
        settings["menuBarAutoRepairEnabled"] = True
        # New companies start hidden for a real user; the demo shows the ones
        # it has an account for.
        order = settings.setdefault("coreProviderOrder", [])
        visible_core = settings.setdefault("visibleCoreProviders", [])
        # Muse is Meta AI's second SubProvider, so its account shows the
        # Meta AI company (`muse` is the representative stored here).
        for tool, account_id in (
            ("devin", "local-devin"),
            ("mistralVibe", "misc-mistralVibe"),
            ("muse", "misc-museAgent"),
        ):
            if account_id not in self.account_ids:
                continue
            if tool not in order:
                order.append(tool)
            if tool not in visible_core:
                visible_core.append(tool)
        settings.setdefault("mcpServer", {})["enabled"] = True
        settings.setdefault("costData", {})["privacyModeEnabled"] = False

        # Show the misc providers that have a recent quota to show. A cache
        # from weeks ago renders as "Resets now" and "Updated 50 days ago",
        # which is a true statement about a plan that lapsed and a poor one
        # about the product.
        quotas = self.output / "quotas"
        fresh_after = ref_seconds(self.now - dt.timedelta(days=self.fresh_days))
        visible: list[str] = []
        for instance in settings.get("miscProviderInstances", []):
            cache = quotas / quota_cache_name(f"misc-{instance['id']}")
            show = False
            if cache.is_file():
                quota = read_json(cache)
                inner = quota.get("quota") or quota
                show = bool(inner.get("buckets")) and float(inner.get("queriedAt", 0)) >= fresh_after
            instance["isVisible"] = show
            if show:
                visible.append(instance["tool"])
        ordered = settings.get("miscProviderOrder") or []
        settings["visibleMiscProviders"] = [tool for tool in ordered if tool in visible] + [
            tool for tool in visible if tool not in ordered
        ]

        machine_ids = []
        for live_id in settings.get("remoteCostIncludedMachineIDs", []):
            machine_ids.append(self.rewrite_text(json.dumps(live_id)).strip('"'))
        settings["remoteCostIncludedMachineIDs"] = machine_ids

        settings["memory"] = memory_settings(self.output_home)

        mini = settings.setdefault("miniWindow", {})
        mini["wasOpen"] = False
        for key in ("savedOriginX", "savedOriginY", "savedPixelOriginX", "savedPixelOriginY", "savedScreenScale"):
            mini.pop(key, None)
        write_json(self.output / "settings.json", settings)
        self.report.append(f"misc providers visible: {len(visible)}")

    def build_demo_accounts(self) -> None:
        accounts = []
        if self.codex_account_id:
            plan = None
            cache = self.output / "quotas" / quota_cache_name(DEMO_CODEX_ACCOUNT_ID)
            if cache.is_file():
                plan = (read_json(cache).get("quota") or read_json(cache)).get("plan")
            accounts.append(
                {
                    "id": DEMO_CODEX_ACCOUNT_ID,
                    "tool": "codex",
                    "alias": "Codex OAuth" if self.codex_source == "oauthCLI" else "Codex",
                    "plan": plan,
                    "source": self.codex_source,
                }
            )
        for account_id, (tool, alias, source) in FIXED_PRIMARY_IDS.items():
            if account_id not in self.account_ids:
                continue
            if account_id.startswith("misc-") and account_id not in DEDICATED_MISC_IDS:
                continue
            cache = read_json(self.output / "quotas" / quota_cache_name(account_id))
            accounts.append(
                {
                    "id": account_id,
                    "tool": tool,
                    "alias": alias,
                    "plan": (cache.get("quota") or cache).get("plan"),
                    "source": source,
                }
            )
        write_json(self.output / "demo_accounts.json", {"schemaVersion": 1, "accounts": accounts})

    def build_static_copies(self) -> None:
        self.copy_json("cost_history.json")
        self.copy_tree_json("cost_snapshots")
        self.copy_json("service_status.json")
        self.fabricate_new_provider_status()
        self.fabricate_new_provider_costs()
        self.copy_json("pricing_cache.json")
        self.copy_json("pricing_refresh_status.json")
        self.copy_tree_json("pricing_sources")
        self.copy_json("layout.json")
        self.copy_json("antigravity_model_labels.json")
        # No mini_window_geometry.json: without one the mini window takes
        # its default place, top-right of the display demo mode presents on.

    def fabricate_new_provider_status(self) -> None:
        """All-operational status pages for providers the source store has
        never fetched. The cache is Swift's `[ToolType: Snapshot]`, which
        encodes as a flat key, value, key, value array."""
        path = self.output / "service_status.json"
        flat = read_json(path) if path.is_file() else []
        present = set(flat[0::2])
        midnight = self.now.replace(hour=0, minute=0, second=0, microsecond=0)
        days = [{"date": ref_seconds(midnight - dt.timedelta(days=offset))} for offset in range(89, -1, -1)]
        pages = {
            "muse": [("Meta AI API", None), ("Muse Code", None)],
            "devin": [("Devin", None), ("Devin CLI", None), ("Windsurf", None), ("API", None)],
            "mistralVibe": [("Chat Completions API", "API"), ("Vibe", "Services"), ("Le Chat", "Services")],
        }
        made = []
        for tool, components in pages.items():
            if tool in present:
                continue
            groups = sorted({group for _, group in components if group})
            flat += [tool, {
                "tool": tool,
                "indicator": "none",
                "description": "",
                "groups": [{"id": group, "name": group} for group in groups],
                "components": [
                    {"id": f"{tool}-{index}", "name": name, "status": "operational", "groupId": group,
                     "uptimePercent": 99.95 - index * 0.02, "recentDays": days}
                    for index, (name, group) in enumerate(components)
                ],
                "recentIncidents": [],
                "updatedAt": ref_seconds(self.now - dt.timedelta(minutes=6)),
            }]
            made.append(tool)
        if made:
            write_json(path, flat)
            self.report.append("fabricated status: " + ", ".join(made))

    def fabricate_new_provider_costs(self) -> None:
        """Two weeks of per-model cost for Devin and Mistral Vibe, priced at
        the bundled API rates, in the cost snapshot cache's own shape."""
        directory = self.output / "cost_snapshots"
        templates = sorted(directory.glob("*.json")) if directory.is_dir() else []
        if not templates:
            return
        envelope = read_json(templates[0])
        providers = {
            "devin": ("swe-1.7", 1.9e-6, 1_400_000),
            "mistralVibe": ("mistral-vibe-cli-latest", 3.1e-6, 650_000),
        }
        rng = random.Random(f"costs:{self.now.date()}")
        midnight = self.now.replace(hour=0, minute=0, second=0, microsecond=0)
        made = []
        for tool, (model, usd_per_token, daily_tokens) in providers.items():
            target = directory / f"{tool}.json"
            if target.is_file():
                continue
            daily, heat = [], [[0] * 24 for _ in range(7)]
            daily_models = {}
            for offset in range(13, -1, -1):
                day = midnight - dt.timedelta(days=offset)
                tokens = 0 if day.weekday() == 6 else int(daily_tokens * rng.uniform(0.35, 1.4))
                if offset == 0:
                    tokens = int(tokens * min(1.0, self.now.hour / 18))
                cost = round(tokens * usd_per_token, 4)
                daily.append({"date": ref_seconds(day), "totalTokens": tokens, "costUSD": cost})
                if tokens:
                    key = day.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
                    daily_models[key] = [{"modelName": model, "totalTokens": tokens, "costUSD": cost}]
                    for hour in range(9, 19):
                        heat[(day.isoweekday() % 7)][hour] += tokens // 10
            hourly = []
            for hour in range(self.now.hour + 1):
                tokens = daily[-1]["totalTokens"] // max(1, self.now.hour + 1) if 9 <= hour <= 19 else 0
                hourly.append({"date": ref_seconds(midnight + dt.timedelta(hours=hour)), "totalTokens": tokens,
                               "costUSD": round(tokens * usd_per_token, 4)})

            def window(days: int) -> tuple[int, float]:
                rows = daily[-days:]
                return sum(r["totalTokens"] for r in rows), round(sum(r["costUSD"] for r in rows), 4)

            today, week, month = window(1), window(7), window(14)
            snapshot = {
                "tool": tool,
                "todayCostUSD": today[1], "last7DaysCostUSD": week[1],
                "last30DaysCostUSD": month[1], "allTimeCostUSD": month[1],
                "todayTokens": today[0], "last7DaysTokens": week[0],
                "last30DaysTokens": month[0], "allTimeTokens": month[0],
                "todayRequests": today[0] // 24_000, "last7DaysRequests": week[0] // 24_000,
                "last30DaysRequests": month[0] // 24_000, "allTimeRequests": month[0] // 24_000,
                "dailyHistory": daily,
                "todayHourlyHistory": hourly,
                "yesterdayHourlyHistory": [],
                "recentHourlyHistory": hourly,
                "hourlyCoverageStart": ref_seconds(midnight),
                "heatmap": {"tool": tool, "cells": heat, "totalTokens": month[0]},
                "modelBreakdowns": [{"modelName": model, "totalTokens": month[0], "costUSD": month[1]}],
                "last7DaysModelBreakdowns": [{"modelName": model, "totalTokens": week[0], "costUSD": week[1]}],
                "dailyModelBreakdown": daily_models,
                "hourlyModelBreakdown": {},
                "jsonlFilesFound": 1,
                "updatedAt": ref_seconds(self.now - dt.timedelta(minutes=3)),
            }
            write_json(target, {**envelope, "snapshot": snapshot})
            made.append(tool)
        if made:
            self.report.append("fabricated costs: " + ", ".join(made))

    # -- fabricated: sessions ----------------------------------------------------

    def build_sessions(self) -> None:
        sessions = demo_sessions(self.now, self.random)
        counts: dict[str, int] = {}
        for session in sessions:
            writer = SESSION_WRITERS[session["harness"]]
            writer(self.output_home, session)
            counts[session["harness"]] = counts.get(session["harness"], 0) + 1
        self.report.append("sessions: " + ", ".join(f"{k} {v}" for k, v in sorted(counts.items())))

    # -- fabricated: skills ------------------------------------------------------

    def build_skills(self) -> None:
        ssot = self.output_home / ".agents" / "skills"
        ssot.mkdir(parents=True, exist_ok=True)
        app_dirs = {
            "codex": self.output_home / ".codex" / "skills",
            "claude": self.output_home / ".claude" / "skills",
            "gemini": self.output_home / ".gemini" / "skills",
            "antigravity": self.output_home / ".gemini" / "config" / "skills",
            "grok": self.output_home / ".grok" / "skills",
            "cursor": self.output_home / ".cursor" / "skills",
        }
        for path in app_dirs.values():
            path.mkdir(parents=True, exist_ok=True)

        registry = []
        base = self.now - dt.timedelta(days=40)
        for index, skill in enumerate(DEMO_SKILLS):
            directory = ssot / skill["name"]
            directory.mkdir(parents=True, exist_ok=True)
            (directory / "SKILL.md").write_text(skill_markdown(skill))
            for extra_name, extra_body in skill.get("files", {}).items():
                extra = directory / extra_name
                extra.parent.mkdir(parents=True, exist_ok=True)
                extra.write_text(extra_body)
            apps = {}
            for app in skill["apps"]:
                link = app_dirs[app] / skill["name"]
                if link.is_symlink() or link.exists():
                    link.unlink()
                os.symlink(str(directory.resolve()), str(link))
                apps[app] = {"method": "symlink", "adopted": False}
            installed = base + dt.timedelta(days=index * 1.7, hours=self.random.uniform(0, 9))
            registry.append(
                {
                    "id": f"local:{skill['name']}",
                    "name": skill["name"],
                    "description": skill["description"],
                    "directory": skill["name"],
                    "installedAt": ref_seconds(installed),
                    "updatedAt": ref_seconds(installed + dt.timedelta(seconds=2)),
                    "contentHash": skill_directory_hash(directory),
                    "apps": apps,
                }
            )
        write_json(
            self.output / "skills.json",
            {
                "schemaVersion": 1,
                "discoverRepos": ["anthropics/skills", "AstroQore/vibe-bar", "cloudflare/skills"],
                "skills": registry,
            },
        )
        # Exercise the distinction between a projection and the harness's
        # native effective state in the Skills screenshot.
        codex_config = self.output_home / ".codex" / "config.toml"
        codex_config.write_text(
            "[[skills.config]]\n"
            f'path = "{ssot / "release-notes" / "SKILL.md"}"\n'
            "enabled = false\n"
        )
        write_json(
            self.output_home / ".claude" / "settings.json",
            {"skillOverrides": {"sandbox-sdk": "off"}},
        )
        write_json(
            self.output_home / ".gemini" / "settings.json",
            {"skills": {"enabled": True, "disabled": ["docx"]}},
        )
        (self.output_home / ".grok" / "config.toml").write_text(
            '[skills]\ndisabled = ["wrangler"]\n'
        )
        # Mistral Vibe reads `~/.agents/skills` itself; its switch is a
        # top-level name list in its own config.
        vibe_config = self.output_home / ".vibe" / "config.toml"
        vibe_config.parent.mkdir(parents=True, exist_ok=True)
        vibe_config.write_text('disabled_skills = ["pptx"]\n')
        self.report.append(f"skills: {len(registry)} across {len(app_dirs)} harness dirs")

    # -- fabricated: MCP servers ---------------------------------------------------

    def build_mcp(self) -> None:
        """MCP servers in each agent's own config file, for the Library's MCP
        page: stdio and HTTP, some defined identically in several agents (one
        server, shared), one defined differently in one agent, one file the
        Library cannot parse, and one server a Claude Code plugin brings."""
        home = self.output_home
        code = f"{EXAMPLE_HOME}/Code"
        filesystem = {"command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", code]}
        playwright = {"command": "npx", "args": ["-y", "@playwright/mcp@latest"]}
        write_json(
            home / ".claude.json",
            {
                "mcpServers": {
                    "filesystem": {"type": "stdio", **filesystem},
                    "playwright": {"type": "stdio", **playwright},
                    "github": {"type": "http", "url": "https://api.githubcopilot.com/mcp/"},
                    "sentry": {"type": "http", "url": "https://mcp.sentry.dev/mcp"},
                    "postgres": {
                        "type": "stdio",
                        "command": "uvx",
                        "args": ["postgres-mcp", "--access-mode=restricted"],
                    },
                }
            },
        )
        codex_config = home / ".codex" / "config.toml"
        with codex_config.open("a") as handle:
            handle.write(
                "\n[mcp_servers.filesystem]\n"
                'command = "npx"\n'
                f'args = ["-y", "@modelcontextprotocol/server-filesystem", "{code}"]\n'
                "\n[mcp_servers.playwright]\n"
                'command = "npx"\n'
                'args = ["-y", "@playwright/mcp@latest"]\n'
                "\n[mcp_servers.context7]\n"
                'url = "https://mcp.context7.com/mcp"\n'
            )
        write_json(
            home / ".cursor" / "mcp.json",
            {
                "mcpServers": {
                    "filesystem": filesystem,
                    "context7": {"url": "https://mcp.context7.com/mcp"},
                    "linear": {"url": "https://mcp.linear.app/sse"},
                }
            },
        )
        gemini_settings = home / ".gemini" / "settings.json"
        gemini = read_json(gemini_settings) if gemini_settings.is_file() else {}
        gemini["mcpServers"] = {
            "filesystem": filesystem,
            # Same name, different arguments: drawn as "differs" in Gemini CLI.
            "playwright": {"command": "npx", "args": ["-y", "@playwright/mcp@latest", "--headless"]},
        }
        write_json(gemini_settings, gemini)
        with (home / ".grok" / "config.toml").open("a") as handle:
            handle.write(
                "\n[mcp_servers.memory]\n"
                'command = "npx"\n'
                'args = ["-y", "@modelcontextprotocol/server-memory"]\n'
            )
        # A file the Library cannot parse: its row reports the problem.
        broken = home / ".gemini" / "config" / "mcp_config.json"
        broken.parent.mkdir(parents=True, exist_ok=True)
        broken.write_text('{\n  "mcpServers": {\n    "filesystem": {"command": "npx",\n')
        # One server a Claude Code plugin brings with it: listed read-only.
        plugin_id = "notion@claude-plugins-official"
        plugin_dir = home / ".claude" / "plugins" / "cache" / "claude-plugins-official" / "notion" / "1.0.0"
        (plugin_dir / ".claude-plugin").mkdir(parents=True, exist_ok=True)
        write_json(plugin_dir / ".claude-plugin" / "plugin.json", {"name": "notion", "description": "Notion workspace tools"})
        write_json(plugin_dir / ".mcp.json", {"mcpServers": {"notion": {"type": "http", "url": "https://mcp.notion.com/mcp"}}})
        write_json(
            home / ".claude" / "plugins" / "installed_plugins.json",
            {"version": 2, "plugins": {plugin_id: [{"scope": "user", "installPath": str(plugin_dir), "version": "1.0.0"}]}},
        )
        claude_settings = home / ".claude" / "settings.json"
        settings = read_json(claude_settings) if claude_settings.is_file() else {}
        settings.setdefault("enabledPlugins", {})[plugin_id] = True
        write_json(claude_settings, settings)
        self.report.append("mcp: 9 servers across 5 agent files, 1 unreadable file, 1 plugin server")

    # -- driver ------------------------------------------------------------------

    def build(self) -> None:
        self.output.mkdir(parents=True, exist_ok=True)
        os.chmod(self.output, 0o700)
        self.discover_accounts()
        self.build_remote()  # first: fills the remote id map other files use
        self.build_quota_caches()
        self.build_timelines()
        self.build_ledger()
        self.build_settings()
        self.build_demo_accounts()
        self.build_static_copies()
        self.build_sessions()
        self.build_skills()
        self.build_mcp()
        self.report.append(build_memory_vault(self.output_home, self.now, self.random))
        (self.output_home / MARKER_FILE).write_text(
            "Vibe Bar demo home. Generated by Scripts/demo_home.py; safe to delete.\n"
            "Point the app at it with VIBEBAR_DEMO_HOME=<this directory>.\n"
            "This file is the marker that lets the script wipe and rebuild the tree.\n"
        )


# ---------------------------------------------------------------------------
# Fabricated memory vault
# ---------------------------------------------------------------------------

DEMO_VAULT_ID = "4f1c2b9a7d3e6a10"
DEMO_VAULT_DIR = Path("Documents") / "Memory Vault"
CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"


def demo_vault_path(home: Path) -> Path:
    return home / DEMO_VAULT_DIR


def memory_settings(home: Path) -> dict:
    """`AppSettings.memory`: the demo vault bound, tools as they ship."""
    return {
        "binding": {"vaultID": DEMO_VAULT_ID, "path": str(demo_vault_path(home))},
        "allowWriteTools": True,
        "dailyBrief": True,
    }


def _ulid(rng: random.Random) -> str:
    return "01J" + "".join(rng.choice(CROCKFORD) for _ in range(23))


# (slug, title, scope prefix, lead)
MEMORY_HUBS = [
    ("storefront-web", "Storefront Web", "project", "Customer-facing shop front: Next.js app, edge-cached."),
    ("ingest-pipeline", "Ingest Pipeline", "project", "Batch and streaming ingestion into the warehouse."),
    ("ops-runbook", "Ops Runbook", "project", "Shared operational procedures for the on-call rotation."),
    ("mobile-client", "Mobile Client", "project", "The iOS and Android client sharing one Kotlin core."),
    ("design-tokens", "Design Tokens", "project", "Colour, type and spacing tokens published to every app."),
    ("vibe-bar", "Vibe Bar", "project", "Menu-bar app for agent quota, cost and sessions."),
    ("build-mac", "Build Mac", "host", "The shared Apple-silicon build machine in the office rack."),
    ("edge-relay", "Edge Relay", "host", "Small VPS that relays webhooks into the private network."),
    ("object-store", "Object Store", "service", "S3-compatible bucket storage for artifacts and backups."),
    ("claude-code", "Claude Code", "harness", "How the team runs Claude Code: permissions, hooks, skills."),
    ("codex", "Codex", "harness", "Codex CLI conventions and the shared configuration."),
]

# hub slug → [(kind, title, status, volatility, source, pinned)]
MEMORY_NOTES = {
    "storefront-web": [
        ("decision", "Use ISR for product pages instead of full SSR", "active", "stable", "verified", True),
        ("runbook", "Roll back a bad storefront deploy", "active", "slow", "verified", False),
        ("incident", "Checkout 502s after CDN config change", "active", "stable", "verified", False),
        ("fact", "Image CDN caps transforms at 4096 px", "active", "volatile", "verified", False),
        ("workstream", "Migrate cart to server actions", "active", "slow", "user-stated", False),
        ("decision", "Keep the cart in local storage", "superseded", "stable", "inferred", False),
        ("fact", "Preview deploys expire after 30 days", "candidate", "volatile", "unverified", False),
    ],
    "ingest-pipeline": [
        ("runbook", "Backfill a missed partition", "active", "slow", "verified", False),
        ("fact", "Warehouse loads run hourly at :15", "active", "volatile", "verified", False),
        ("decision", "Parquet over Avro for the landing zone", "active", "stable", "verified", False),
        ("incident", "Duplicate rows after a retried batch", "active", "stable", "verified", False),
        ("reference", "Schema registry subjects and owners", "active", "slow", "user-stated", False),
        ("capability", "The loader can replay a day from object storage", "active", "slow", "verified", False),
    ],
    "ops-runbook": [
        ("runbook", "Rotate the shared deploy key", "active", "slow", "verified", True),
        ("runbook", "Page the secondary when the primary is silent", "active", "stable", "user-stated", False),
        ("preference", "Write incident notes in the past tense", "active", "stable", "user-stated", False),
        ("fact", "Status page updates need two approvers", "active", "slow", "verified", False),
    ],
    "mobile-client": [
        ("decision", "Ship the shared core as a Kotlin Multiplatform module", "active", "stable", "verified", False),
        ("fact", "TestFlight builds need a new build number per upload", "active", "stable", "verified", False),
        ("workstream", "Offline mode for the order history", "active", "slow", "user-stated", False),
        ("incident", "Push tokens lost after the 4.2 migration", "archived", "stable", "verified", False),
        ("fact", "Minimum supported iOS is the last two majors", "candidate", "slow", "inferred", False),
    ],
    "design-tokens": [
        ("decision", "Tokens are the source of truth, not the Figma file", "active", "stable", "user-stated", False),
        ("reference", "Token naming: role-scale-state", "active", "stable", "verified", False),
        ("runbook", "Publish a token release to every app", "active", "slow", "verified", False),
    ],
    "vibe-bar": [
        ("decision", "Read-only browse view for the memory page", "active", "stable", "user-stated", False),
        ("runbook", "Capture README screenshots from demo mode", "active", "slow", "verified", True),
        ("fact", "Session index refresh runs on a budget", "active", "slow", "verified", False),
        ("workstream", "Agent library parity", "active", "slow", "user-stated", False),
        ("fact", "Build output is .build/Vibe Bar.app", "active", "stable", "verified", False),
        ("decision", "Unsandboxed, every home path through one helper", "active", "stable", "verified", False),
        ("incident", "Menu-bar icon hidden by a stale allow-list entry", "active", "stable", "verified", False),
        ("fact", "Quota polling cadence is five minutes", "active", "volatile", "verified", False),
    ],
    "build-mac": [
        ("fact", "Xcode 26 is the default toolchain", "active", "volatile", "verified", False),
        ("runbook", "Free disk space on the build Mac", "active", "slow", "verified", False),
        ("fact", "Runner keeps 3 derived-data caches", "active", "slow", "inferred", False),
    ],
    "edge-relay": [
        ("fact", "Relay listens on 443 only", "active", "volatile", "verified", False),
        ("runbook", "Renew the relay certificate", "active", "slow", "verified", False),
    ],
    "object-store": [
        ("fact", "Lifecycle rule deletes CI artifacts after 14 days", "active", "volatile", "verified", False),
        ("decision", "Separate buckets for backups and artifacts", "active", "stable", "verified", False),
    ],
    "claude-code": [
        ("preference", "Reply in the language the user wrote in", "active", "stable", "user-stated", True),
        ("capability", "Skills load from ~/.agents/skills", "active", "slow", "verified", False),
        ("fact", "Auto mode asks before network writes", "active", "volatile", "verified", False),
    ],
    "codex": [
        ("fact", "Codex reads AGENTS.md from the repo root", "active", "slow", "verified", False),
        ("preference", "Run the tests before claiming a fix", "active", "stable", "user-stated", False),
    ],
}

MEMORY_GLOBAL_NOTES = [
    ("preference", "Commit subjects are imperative and under 70 characters", "active", "stable", "user-stated"),
    ("preference", "Prefer worktrees for any non-trivial change", "active", "stable", "user-stated"),
    ("fact", "Team calendar uses the Asia/Shanghai time zone", "active", "stable", "verified"),
    ("reference", "Where the shared design docs live", "active", "slow", "user-stated"),
    ("fact", "Weekly review happens on Thursdays", "candidate", "volatile", "unverified"),
    ("decision", "One vault for every agent's memory", "active", "stable", "user-stated"),
]

MEMORY_DOMAIN = {
    "example-portal": ("Example Portal (sample)", [
        ("fact", "Sample: portal release window is Tuesday", "active", "volatile", "verified"),
        ("runbook", "Sample: reset a demo tenant", "active", "slow", "verified"),
        ("decision", "Sample: tenants are isolated per schema", "active", "stable", "user-stated"),
        ("reference", "Sample: placeholder contact list", "active", "slow", "user-stated"),
    ]),
    "example-billing": ("Example Billing (sample)", [
        ("fact", "Sample: invoices close on the last business day", "active", "slow", "verified"),
        ("incident", "Sample: duplicated invoice e-mail", "active", "stable", "verified"),
        ("workstream", "Sample: usage-based pricing pilot", "candidate", "slow", "inferred"),
    ]),
}


def _memory_note(
    rng: random.Random, kind: str, title: str, status: str, scope: str, entities: list[str],
    updated: dt.datetime, volatility: str = "stable", source: str = "verified",
    pinned: bool = False, body: str | None = None,
) -> str:
    stamp = updated.replace(microsecond=0).isoformat()
    lines = [
        "---",
        f"id: {_ulid(rng)}",
        f"kind: {kind}",
        f"title: {json.dumps(title, ensure_ascii=False)}",
        f"status: {status}",
        f"scope: {scope}",
    ]
    if entities:
        lines.append("entities: [" + ", ".join(f'"[[{e}]]"' for e in entities) + "]")
    lines += [
        "origin: agent" if kind != "preference" else "origin: user",
        "author: demo",
        f"created: {(updated - dt.timedelta(days=rng.randint(0, 40))).replace(microsecond=0).isoformat()}",
        f"updated: {stamp}",
        f"verified: {updated.date().isoformat()}",
        f"volatility: {volatility}",
        "confidence: high",
        f"source: {source}",
    ]
    if status == "superseded":
        lines.append('superseded_by: ["demo-replacement"]')
    if pinned:
        lines.append("pinned: true")
    lines.append("---")
    text = body or (
        f"# {title}\n\n"
        "A fabricated note for Vibe Bar's demo mode. It reads like a real memory "
        "entry so the Workbench has something to show, and refers to nothing real.\n\n"
        "## Why\n\nWritten by `Scripts/demo_home.py`.\n"
    )
    return "\n".join(lines) + "\n" + text


def build_memory_vault(home: Path, now: dt.datetime, rng: random.Random) -> str:
    """A format 2 vault inside the demo home, registered with Obsidian there
    and bound in settings (`memory_settings`). Every note is fabricated."""
    vault = demo_vault_path(home)
    count = 0

    def write(relative: str, text: str) -> None:
        nonlocal count
        path = vault / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        if relative.endswith(".md"):
            count += 1

    def ago(days: float) -> dt.datetime:
        return now - dt.timedelta(days=days, minutes=rng.randint(0, 600))

    write("_system/memory.json", json.dumps({
        "format": 2,
        "restricted": ["company"],
        "cold": ["archive", "agents"],
        "timezone": "Asia/Shanghai",
        "brief": {"maxChars": 4000},
        # Another Mac generates: the demo app never writes the brief or hub
        # blocks into this vault.
        "generator": "demo-other-mac",
    }, indent=2) + "\n")

    for index, (slug, title, prefix, lead) in enumerate(MEMORY_HUBS):
        body = (
            f"# {title}\n\n{lead}\n\n<!-- vibebar:begin state -->\n"
            "Current state: steady; see the linked notes.\n<!-- vibebar:end -->\n"
        )
        write(f"hubs/{slug}.md", _memory_note(
            rng, "hub", title, "active", f"{prefix}:{slug}", [slug], ago(index * 2.5 + 1), body=body,
        ))
        for n, (kind, note_title, status, volatility, source, pinned) in enumerate(MEMORY_NOTES.get(slug, [])):
            # A volatile note verified long ago reads as stale.
            days = rng.uniform(0.5, 30) if volatility != "volatile" or n % 2 else rng.uniform(35, 80)
            name = f"notes/2026/{slug}-{n:02d}.md"
            write(name, _memory_note(
                rng, kind, note_title, status, f"{prefix}:{slug}", [slug], ago(days),
                volatility=volatility, source=source, pinned=pinned,
            ))
    write("user/preferences.md", _memory_note(
        rng, "hub", "User preferences", "active", "global", [], ago(3),
        body="# User preferences\n\nStanding preferences every agent reads first.\n",
    ))
    for n, (kind, title, status, volatility, source) in enumerate(MEMORY_GLOBAL_NOTES):
        write(f"notes/2026/global-{n:02d}.md", _memory_note(
            rng, kind, title, status, "global", [], ago(rng.uniform(1, 60)), volatility=volatility, source=source,
        ))

    for slug, (title, notes) in MEMORY_DOMAIN.items():
        write(f"company/hubs/{slug}.md", _memory_note(
            rng, "hub", title, "active", f"project:{slug}", [slug], ago(rng.uniform(2, 20)),
            body=f"# {title}\n\nPlaceholder hub of the segregated demo domain.\n",
        ))
        for n, (kind, note_title, status, volatility, source) in enumerate(notes):
            write(f"company/notes/{slug}-{n:02d}.md", _memory_note(
                rng, kind, note_title, status, f"project:{slug}", [slug], ago(rng.uniform(1, 40)),
                volatility=volatility, source=source,
            ))

    for n in range(18):
        write(f"archive/2025-imports/import-{n:02d}.md", _memory_note(
            rng, ["fact", "decision", "runbook", "reference"][n % 4], f"Imported note {n + 1} from the old wiki",
            "archived", "global", [], ago(200 + n * 6),
        ))
    for n in range(9):
        write(f"agents/legacy-auto-memory/entry-{n:02d}.md", _memory_note(
            rng, "fact", f"Legacy agent memory entry {n + 1}", "archived", "global", [], ago(150 + n * 9),
        ))

    registry = home / "Library" / "Application Support" / "obsidian" / "obsidian.json"
    write_json(registry, {"vaults": {DEMO_VAULT_ID: {
        "path": str(vault), "ts": int(now.timestamp() * 1000), "open": True,
    }}})
    return f"memory vault: {count} notes at {vault}"


def build_memory_only(output_home: Path, now: dt.datetime, seed: int) -> str:
    """A demo home holding only the memory vault and the settings that bind
    it: nothing is read from any source store."""
    store = output_home / ".vibebar"
    store.mkdir(parents=True, exist_ok=True)
    os.chmod(store, 0o700)
    write_json(store / "settings.json", {
        "launchAtLogin": False,
        "mockEnabled": False,
        "updateChannel": "main",
        "memory": memory_settings(output_home),
    })
    line = build_memory_vault(output_home, now, random.Random(seed))
    (output_home / MARKER_FILE).write_text(
        "Vibe Bar demo home (memory only). Generated by Scripts/demo_home.py; safe to delete.\n"
    )
    return line


# ---------------------------------------------------------------------------
# Fabricated sessions
# ---------------------------------------------------------------------------

PROJECTS = {
    "storefront-web": f"{EXAMPLE_HOME}/Code/storefront-web",
    "ingest-pipeline": f"{EXAMPLE_HOME}/Code/ingest-pipeline",
    "ops-runbook": f"{EXAMPLE_HOME}/Code/ops-runbook",
    "mobile-client": f"{EXAMPLE_HOME}/Code/mobile-client",
    "design-tokens": f"{EXAMPLE_HOME}/Code/design-tokens",
    "vibe-bar": f"{EXAMPLE_HOME}/Code/vibe-bar",
}


def demo_sessions(now: dt.datetime, rng: random.Random) -> list[dict]:
    """Sessions newest-first; the first one is the transcript the Sessions
    page opens on, so it carries a full conversation."""
    h = dt.timedelta(hours=1)
    m = dt.timedelta(minutes=1)
    return [
        {
            "harness": "claude-code",
            "project": "vibe-bar",
            "model": "claude-opus-5",
            "branch": "feat/usage-filters",
            "started": now - 2 * h - 14 * m,
            "turns": [
                ("user", "The harness filter chips on the Usage Stats page scroll off the right edge at the default window width. Can you make the row wrap instead, and keep the selected chip visible?"),
                ("assistant", "I'll look at how the chip row is laid out first — it is an HStack inside a horizontal ScrollView in `UsageFiltersBar.swift` — and then decide between wrapping and a trailing overflow menu."),
                ("tool", "Read Sources/VibeBarApp/Views/Workbench/UsageFiltersBar.swift"),
                ("tool", "Grep harnessChips( Sources/VibeBarApp"),
                ("assistant", "Wrapping is the better fit: the chips are a filter, not a tab bar, so two rows read fine and nothing needs to scroll. The existing `FlowLayout` in `ColumnMasonryLayout.swift` already handles wrapping with a fixed spacing, so I'll reuse it rather than add another layout type.\n\nChanges:\n- Replace the `ScrollView(.horizontal)` with `FlowLayout(spacing: 6)`.\n- Drop the `scrollTo(selected)` call, which no longer applies.\n- Keep the `All harnesses` chip pinned first by sorting it ahead of the rest."),
                ("tool", "Edit Sources/VibeBarApp/Views/Workbench/UsageFiltersBar.swift"),
                ("tool", "Bash swift build 2>&1 | tail -3"),
                ("tool", "Build complete! (41.2s)"),
                ("assistant", "Builds clean. I also checked the Settings › Layout page, which embeds the same bar in a narrower column — it wraps to three rows there and the selected chip stays in view.\n\nOne thing worth a look: with twelve harnesses the second row starts with `Gemini CLI`, which is deprecated. Do you want it hidden when it has no usage in the selected range?"),
                ("user", "Yes, hide it when it has nothing in range. Then run the tests."),
                ("tool", "Edit Sources/VibeBarApp/Controllers/UsageStatsViewModel.swift"),
                ("tool", "Bash swift test 2>&1 | tail -5"),
                ("tool", "Executed 212 tests, with 0 failures (0 unexpected) in 18.409 seconds"),
                ("assistant", "Done. Harnesses with zero requests in the selected range are filtered out of the chip row (they stay in the breakdown tables so the totals do not change), and all 212 tests pass.\n\nSummary of the diff:\n- `UsageFiltersBar.swift`: chips wrap with `FlowLayout`, `All harnesses` pinned first.\n- `UsageStatsViewModel.swift`: `visibleHarnesses` excludes zero-request harnesses.\n- No new files, no settings changes."),
            ],
        },
        {
            "harness": "codex",
            "project": "ingest-pipeline",
            "model": "gpt-5.6-sol",
            "started": now - 3 * h - 41 * m,
            "turns": [
                ("user", "Backfill the events table from the archived parquet files for July, in 1-day batches, and stop on the first batch whose row count disagrees with the manifest."),
                ("assistant", "I'll read the manifest format and the existing loader before writing the backfill, so the batch boundaries line up with what the nightly job produces."),
                ("tool", "shell: ls data/archive/2026/07 | head"),
                ("tool", "shell: sed -n 1,80p loaders/manifest.py"),
                ("assistant", "The manifest keys batches by `YYYY-MM-DD` and records `row_count` per file, so a per-day reconciliation is straightforward. I've added `scripts/backfill_events.py`: it iterates the days, loads each parquet into a staging table, compares `COUNT(*)` with the manifest, and only then swaps the partition in. A mismatch aborts with the day and both counts.\n\nDry run over July: 31 batches, all counts match. Run it for real?"),
                ("user", "Go ahead and run it against the local database"),
                ("tool", "shell: python scripts/backfill_events.py --from 2026-07-01 --to 2026-07-31 --apply"),
                ("tool", "2026-07-01 … 2026-07-31: 31 batches applied, 4,812,330 rows, 0 mismatches"),
                ("assistant", "Backfill complete: 31 batches, 4,812,330 rows, no mismatches. The staging table is dropped and the script is idempotent, so re-running a day is safe."),
            ],
        },
        {
            "harness": "grok-build",
            "project": "storefront-web",
            "model": "grok-4.6",
            "started": now - 5 * h - 3 * m,
            "title": "Checkout step indicator loses state on refresh",
            "summary": "Persisted the checkout step in the URL hash and restored it on load; added a Playwright test for the refresh case.",
            "turns": [
                ("user", "Reloading on step 3 of checkout drops the user back to step 1. Persist the step and write a test for it."),
                ("assistant", "The step lives only in component state. I'll mirror it into the URL hash (`#step=3`), read it back on mount, and guard against a hash pointing past the last completed step."),
                ("tool", "edit src/checkout/StepIndicator.tsx"),
                ("tool", "run npx playwright test tests/checkout-refresh.spec.ts"),
                ("assistant", "Refreshing on step 3 now lands on step 3; jumping to step 4 by hand is clamped back to 3 because payment has not been entered. One new Playwright test covers both."),
            ],
        },
        {
            "harness": "muse-code",
            "project": "storefront-web",
            "model": "muse-spark-1.3",
            "started": now - 6 * h - 18 * m,
            "turns": [
                ("user", "Product images on the category page load at full resolution on phones. Serve responsive sizes instead."),
                ("tool", "read_file:src/components/ProductCard.tsx"),
                ("tool", "export function ProductCard({ product }) { return <img src={product.imageUrl} alt={product.name} /> }"),
                ("assistant", "The card renders the original upload directly. The image CDN already accepts a `w` parameter, so I'll build a `srcset` at 320, 640 and 960 px with `sizes` matching the grid breakpoints, and keep the original as the fallback `src`."),
                ("tool", "edit_file:src/components/ProductCard.tsx"),
                ("tool", "Applied 1 edit to src/components/ProductCard.tsx"),
                ("assistant", "Done. On a 390 px viewport the category page now requests the 640 px rendition (2x) instead of the 2400 px original, which cuts the first-load image weight from 9.1 MB to 1.2 MB."),
            ],
        },
        {
            "harness": "devin",
            "project": "mobile-client",
            "model": "swe-1.7",
            "started": now - 6 * h - 51 * m,
            "turns": [
                ("user", "The offline banner flickers when the app comes back to the foreground. Find out why."),
                ("tool", "read_file:src/network/Reachability.ts"),
                ("tool", "export function useReachability() { const [online, setOnline] = useState(false) ... }"),
                ("assistant", "The hook starts every mount as offline and only flips to online after the first NetInfo event, so each foreground resume paints the banner for one frame. I'll seed the state from `NetInfo.fetch()` synchronously cached at launch and debounce drops shorter than 800 ms."),
                ("tool", "edit_file:src/network/Reachability.ts"),
                ("tool", "Applied 1 edit to src/network/Reachability.ts"),
                ("assistant", "Fixed. Resuming from background no longer shows the banner, and pulling the network for more than 800 ms still does. Added a unit test that mounts the hook with a cached online state."),
            ],
        },
        {
            "harness": "mistral-vibe",
            "project": "design-tokens",
            "model": "mistral-vibe-cli-latest",
            "started": now - 7 * h - 5 * m,
            "turns": [
                ("user", "Generate the dark-mode variants for the new surface tokens and check their contrast against text-primary."),
                ("tool", "read_file:tokens/surface.json"),
                ("tool", "{\"surface\": {\"raised\": \"#FFFFFF\", \"sunken\": \"#F4F4F5\", \"overlay\": \"#FAFAFA\"}}"),
                ("assistant", "Three surfaces need dark variants. I'll derive them from the neutral ramp (raised #1C1C1F, sunken #111113, overlay #242428) and run the contrast checker against text-primary #EDEDEF."),
                ("tool", "bash:npm run tokens:contrast"),
                ("tool", "raised 14.2:1  sunken 16.1:1  overlay 12.9:1  — all pass AAA"),
                ("assistant", "Added the dark variants to `tokens/surface.json`; all three clear AAA against text-primary (lowest is overlay at 12.9:1)."),
            ],
        },
        {
            "harness": "claude-code",
            "project": "ops-runbook",
            "model": "claude-sonnet-5",
            "branch": "main",
            "started": now - 7 * h - 22 * m,
            "turns": [
                ("user", "Reconcile the on-call rotation in rotation.yaml with the calendar export in exports/august.ics and list every week where they disagree."),
                ("tool", "Read rotation.yaml"),
                ("tool", "Bash python3 -c \"import icalendar\" || pip install icalendar"),
                ("assistant", "Two weeks disagree:\n\n- Aug 10–16: `rotation.yaml` names the platform team, the calendar has the data team.\n- Aug 24–30: the calendar has a swap that never made it into the file.\n\nEverything else matches. I have not changed either source — which one is authoritative?"),
            ],
        },
        {
            "harness": "chatgpt-work",
            "project": "design-tokens",
            "model": "gpt-5.6-sol",
            "started": now - 9 * h,
            "turns": [
                ("user", "Rename the `brand-*` color tokens to `accent-*` across the token JSON, the Tailwind config, and the Storybook docs. Keep a deprecated alias for one release."),
                ("assistant", "Renaming 14 tokens. I'll keep `brand-*` as aliases that resolve to the new names and emit a build-time deprecation warning, so consumers have a release to migrate."),
                ("tool", "shell: rg -l 'brand-' tokens tailwind.config.ts stories"),
                ("tool", "shell: node scripts/build-tokens.js"),
                ("assistant", "14 tokens renamed, 14 aliases added, Storybook rebuilt. The aliases are tagged `deprecated: true` in the token JSON so the docs page lists them under a separate heading."),
            ],
        },
        {
            "harness": "codex",
            "project": "mobile-client",
            "model": "gpt-5.6-sol",
            "started": now - 11 * h - 30 * m,
            "turns": [
                ("user", "Audit the dependency manifest for packages that have not been updated upstream in over a year and say which ones are load-bearing."),
                ("tool", "shell: cat Package.swift"),
                ("tool", "shell: for p in $(grep -o 'url: \"[^\"]*\"' Package.swift | cut -d'\"' -f2); do echo $p; done"),
                ("assistant", "Three packages are older than a year: a keychain wrapper (used in 2 files, trivially replaceable), a JSON schema validator (used only in tests), and the charting library (used across 19 views — load-bearing, and the hardest to swap). I'd keep the chart library and open an issue upstream; the other two can go in a day."),
            ],
        },
        {
            "harness": "claude-cowork",
            "project": "ops-runbook",
            "model": "claude-opus-5",
            "branch": "main",
            "started": now - 26 * h,
            "turns": [
                ("user", "Turn the incident notes from last Tuesday into a postmortem using the template in docs/postmortem-template.md."),
                ("tool", "Read docs/postmortem-template.md"),
                ("tool", "Read incidents/2026-08-11.md"),
                ("assistant", "Drafted `incidents/2026-08-11-postmortem.md`. Timeline, impact and detection are filled from the notes; the root cause section quotes the config diff; the action items are the three the notes already agreed on plus one I added — alerting on the queue depth that was visible 40 minutes before the page."),
            ],
        },
        {
            "harness": "claude-code",
            "project": "storefront-web",
            "model": "claude-opus-5",
            "branch": "fix/cart-rounding",
            "started": now - 31 * h,
            "turns": [
                ("user", "Cart totals are off by a cent when a percentage discount applies to three or more items. Find out why and fix it."),
                ("tool", "Grep applyDiscount src/cart"),
                ("tool", "Read src/cart/pricing.ts"),
                ("assistant", "The discount is applied per line and rounded per line, then summed. Three items at $9.99 with 15% off round to $8.49 each ($25.47), while the intended total is 85% of $29.97 = $25.47 — but at four items the per-line rounding drifts by a cent. Fix: compute the discount on the subtotal and distribute the remainder to the last line, which is what the invoice PDF already does."),
                ("tool", "Edit src/cart/pricing.ts"),
                ("tool", "Bash npm test -- pricing"),
                ("assistant", "Fixed and covered with a property test over 1–12 items and every discount from 1–50%. Totals now match the invoice generator exactly."),
            ],
        },
        {
            "harness": "grok-build",
            "project": "ingest-pipeline",
            "model": "grok-4.6",
            "started": now - 2 * dt.timedelta(days=1) - 3 * h,
            "title": "Add retry with jitter to the S3 fetcher",
            "summary": "Wrapped the fetch in an exponential backoff with full jitter, capped at 5 attempts; surfaced the attempt count in logs.",
            "turns": [
                ("user", "The S3 fetcher fails the whole batch on a single 503. Add retries with jitter."),
                ("assistant", "Adding exponential backoff with full jitter (base 200 ms, cap 5 s, 5 attempts) around the fetch, and logging the attempt number so a noisy hour is visible in the logs."),
                ("tool", "edit fetchers/s3.py"),
                ("assistant", "Done. A 503 on attempt 1 now retries; a batch only fails after five consecutive failures on the same object."),
            ],
        },
        {
            "harness": "codex",
            "project": "vibe-bar",
            "model": "gpt-5.6-sol",
            "started": now - 2 * dt.timedelta(days=1) - 9 * h,
            "turns": [
                ("user", "Review the open PR for the session index memory bound and tell me whether the page window can still grow without limit on a very large transcript."),
                ("tool", "shell: gh pr diff 211 --name-only"),
                ("tool", "shell: sed -n 1,120p Sources/VibeBarCore/Models/TranscriptPageWindow.swift"),
                ("assistant", "It cannot. The window is capped at 400 messages and the index stores byte offsets rather than message bodies, so a 200 MB transcript costs the same as a 2 MB one until a page is opened. One nit: the cap is a literal in two places; a named constant would keep them from drifting."),
            ],
        },
        {
            "harness": "claude-code",
            "project": "design-tokens",
            "model": "claude-sonnet-5",
            "branch": "main",
            "started": now - 3 * dt.timedelta(days=1) - 2 * h,
            "turns": [
                ("user", "Generate the dark-mode values for every surface token by lowering lightness 6 steps in OKLCH, and show me the before/after table."),
                ("tool", "Bash node scripts/oklch-shift.js --steps -6 --filter surface"),
                ("assistant", "12 surface tokens shifted. The table is in `docs/dark-surfaces.md`; three tokens clipped at the gamut boundary and were clamped, which I've marked with an asterisk."),
            ],
        },
        {
            "harness": "claude-code",
            "project": "mobile-client",
            "model": "claude-opus-5",
            "branch": "feat/offline-queue",
            "started": now - 3 * dt.timedelta(days=1) - 6 * h,
            "turns": [
                ("user", "Design an offline write queue for the notes feature: writes must survive a force quit and replay in order once the network returns."),
                ("assistant", "Proposal: an append-only SQLite table of pending mutations keyed by a monotonic sequence, written in the same transaction as the local change; a replayer that drains in order, stops on the first non-retryable error, and marks the row with the server's response id for idempotency. I'll write the design note first, then the schema."),
                ("tool", "Write docs/offline-queue.md"),
                ("assistant", "Design note written with the table schema, the replay state machine, and the three failure cases (duplicate replay, conflicting server state, app killed mid-replay). Ready to implement when you've had a look."),
            ],
        },
    ]


def _claude_lines(session: dict, cwd: str, session_id: str) -> list[dict]:
    lines = []
    when = session["started"]
    parent = None
    counter = 0
    version = "2.1.8"
    for role, text in session["turns"]:
        when = when + dt.timedelta(seconds=random.Random(counter).randint(12, 140))
        entry_id = stable_uuid(f"{session_id}:{counter}")
        base = {
            "parentUuid": parent,
            "isSidechain": False,
            "userType": "external",
            "cwd": cwd,
            "sessionId": session_id,
            "version": version,
            "gitBranch": session.get("branch", "main"),
            "uuid": entry_id,
            "timestamp": iso(when),
        }
        if role == "user":
            base.update({"type": "user", "message": {"role": "user", "content": text}})
        elif role == "assistant":
            base.update(
                {
                    "type": "assistant",
                    "requestId": "req_" + entry_id.replace("-", "")[:24],
                    "message": {
                        "id": "msg_" + entry_id.replace("-", "")[:24],
                        "type": "message",
                        "role": "assistant",
                        "model": session["model"],
                        "content": [{"type": "text", "text": text}],
                        "stop_reason": "end_turn",
                        "usage": {
                            "input_tokens": 4 + counter * 3,
                            "cache_creation_input_tokens": 0,
                            "cache_read_input_tokens": 18_000 + counter * 900,
                            "output_tokens": max(40, len(text) // 3),
                        },
                    },
                }
            )
        else:  # tool call + result, as Claude Code records them
            name, _, argument = text.partition(" ")
            tool_id = "toolu_" + entry_id.replace("-", "")[:22]
            if name in ("Read", "Grep", "Edit", "Write", "Bash"):
                key = {"Read": "file_path", "Grep": "pattern", "Edit": "file_path", "Write": "file_path", "Bash": "command"}[name]
                lines.append(
                    {
                        **base,
                        "type": "assistant",
                        "message": {
                            "id": "msg_" + entry_id.replace("-", "")[:24],
                            "type": "message",
                            "role": "assistant",
                            "model": session["model"],
                            "content": [{"type": "tool_use", "id": tool_id, "name": name, "input": {key: argument}}],
                            "stop_reason": "tool_use",
                            "usage": {"input_tokens": 3, "cache_read_input_tokens": 19_000, "output_tokens": 60},
                        },
                    }
                )
                parent = entry_id
                counter += 1
                when = when + dt.timedelta(seconds=2)
                result_id = stable_uuid(f"{session_id}:{counter}")
                base = {**base, "uuid": result_id, "parentUuid": parent, "timestamp": iso(when)}
                base.update(
                    {
                        "type": "user",
                        "message": {
                            "role": "user",
                            "content": [{"type": "tool_result", "tool_use_id": tool_id, "content": f"({name} completed)"}],
                        },
                        "toolUseResult": {"stdout": ""},
                    }
                )
                entry_id = result_id
            else:
                # Bare output lines ("Build complete!") ride as tool results.
                base.update(
                    {
                        "type": "user",
                        "message": {
                            "role": "user",
                            "content": [{"type": "tool_result", "tool_use_id": tool_id, "content": text}],
                        },
                        "toolUseResult": {"stdout": text},
                    }
                )
        lines.append(base)
        parent = entry_id
        counter += 1
    session["last_active"] = when
    return lines


def _claude_project_dir(cwd: str) -> str:
    return cwd.replace("/", "-")


def write_claude_code(home: Path, session: dict) -> None:
    cwd = PROJECTS[session["project"]]
    session_id = stable_uuid("claude:" + session["project"] + iso(session["started"]))
    path = home / ".claude" / "projects" / _claude_project_dir(cwd) / f"{session_id}.jsonl"
    _write_jsonl(path, _claude_lines(session, cwd, session_id), session)


def write_claude_cowork(home: Path, session: dict) -> None:
    cwd = PROJECTS[session["project"]]
    session_id = stable_uuid("cowork:" + session["project"] + iso(session["started"]))
    workspace = stable_uuid("cowork-workspace:" + session["project"])
    path = (
        home
        / "Library/Application Support/Claude/local-agent-mode-sessions"
        / workspace
        / ".claude"
        / "projects"
        / _claude_project_dir(cwd)
        / f"{session_id}.jsonl"
    )
    _write_jsonl(path, _claude_lines(session, cwd, session_id), session)


def write_codex(home: Path, session: dict, originator: str = "codex_cli_rs") -> None:
    cwd = PROJECTS[session["project"]]
    session_id = stable_uuid("codex:" + session["project"] + iso(session["started"]))
    when = session["started"]
    lines = [
        {
            "timestamp": iso(when),
            "type": "session_meta",
            "payload": {
                "id": session_id,
                "timestamp": iso(when),
                "cwd": cwd,
                "originator": originator,
                "cli_version": "0.62.0",
                "source": "cli" if originator == "codex_cli_rs" else "vscode",
                "model_provider": "openai",
            },
        },
        {
            "timestamp": iso(when),
            "type": "turn_context",
            "payload": {
                "cwd": cwd,
                "approval_policy": "on-request",
                "sandbox_policy": {"type": "workspace-write"},
                "model": session["model"],
                "effort": "high",
                "summary": "auto",
            },
        },
    ]
    call = 0
    for index, (role, text) in enumerate(session["turns"]):
        when = when + dt.timedelta(seconds=random.Random(index).randint(10, 120))
        if role == "user":
            payload = {"type": "message", "role": "user", "content": [{"type": "input_text", "text": text}]}
        elif role == "assistant":
            payload = {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": text}]}
        elif text.startswith("shell: "):
            call += 1
            payload = {
                "type": "function_call",
                "name": "shell",
                "arguments": json.dumps({"command": ["bash", "-lc", text[len("shell: "):]]}),
                "call_id": f"call_{call}",
            }
        else:
            payload = {"type": "function_call_output", "call_id": f"call_{call}", "output": text}
        lines.append({"timestamp": iso(when), "type": "response_item", "payload": payload})
    lines.append(
        {
            "timestamp": iso(when),
            "type": "event_msg",
            "payload": {
                "type": "token_count",
                "info": {
                    "total_token_usage": {
                        "input_tokens": 48_210,
                        "cached_input_tokens": 41_000,
                        "output_tokens": 3_120,
                        "reasoning_output_tokens": 1_900,
                        "total_tokens": 51_330,
                    },
                    "model_context_window": 272_000,
                },
            },
        }
    )
    session["last_active"] = when
    stamp = session["started"].astimezone(dt.timezone.utc)
    path = (
        home
        / ".codex/sessions"
        / stamp.strftime("%Y/%m/%d")
        / f"rollout-{stamp.strftime('%Y-%m-%dT%H-%M-%S')}-{session_id}.jsonl"
    )
    _write_jsonl(path, lines, session)


def write_chatgpt_work(home: Path, session: dict) -> None:
    write_codex(home, session, originator="codex_work_desktop")


def write_grok_build(home: Path, session: dict) -> None:
    cwd = PROJECTS[session["project"]]
    session_id = stable_uuid("grok:" + session["project"] + iso(session["started"]))
    encoded = urllib.parse.quote(cwd, safe="")
    directory = home / ".grok" / "sessions" / encoded / session_id
    directory.mkdir(parents=True, exist_ok=True)
    when = session["started"]
    history = []
    for index, (role, text) in enumerate(session["turns"]):
        when = when + dt.timedelta(seconds=random.Random(index).randint(10, 120))
        kind = {"user": "user", "assistant": "assistant", "tool": "tool_result"}[role]
        history.append({"type": kind, "content": text, "timestamp": iso(when)})
    session["last_active"] = when
    summary = {
        "info": {"id": session_id, "cwd": cwd, "created_at": iso(session["started"]), "updated_at": iso(when)},
        "generated_title": session["title"],
        "session_summary": session["summary"],
        "current_model_id": session["model"],
        "created_at": iso(session["started"]),
        "last_active_at": iso(when),
        "num_chat_messages": len(history),
    }
    (directory / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    _write_jsonl(directory / "chat_history.jsonl", history, session)


def _write_jsonl(path: Path, lines: list[dict], session: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w") as handle:
        for line in lines:
            handle.write(json.dumps(line, ensure_ascii=False) + "\n")
    stamp = session.get("last_active", session["started"]).timestamp()
    os.utime(path, (stamp, stamp))


def write_muse_code(home: Path, session: dict) -> None:
    """One `session.jsonl` record log, shaped like Muse Code 1.3 writes it:
    `run` events carry the prompt, the committed reply, tool calls and their
    results, and one `model_completed` usage event per model call."""
    cwd = PROJECTS[session["project"]]
    session_id = stable_uuid("muse:" + session["project"] + iso(session["started"]))
    when = session["started"]
    sequence = 0
    lines: list[dict] = []

    def record(payload_type: str, payload: dict, at: dt.datetime) -> None:
        nonlocal sequence
        sequence += 1
        lines.append({
            "schema_version": 1,
            "id": stable_uuid(f"muse-record:{session_id}:{sequence}"),
            "stream": {"kind": "session", "id": session_id},
            "sequence": sequence,
            "recorded_at": int(at.timestamp() * 1_000_000),
            "record_type": "event",
            "payload_type": payload_type,
            "payload": payload,
        })

    def run_event(event: dict, at: dt.datetime) -> None:
        record("runtime.session", {"kind": "run", "run_id": session_id, "event": event}, at)

    record("runtime.session.metadata", {
        "kind": "metadata",
        "record": {"workspace_root": cwd, "provider_id": "meta", "model_id": session["model"]},
    }, when)
    call = 0
    for index, (role, text) in enumerate(session["turns"]):
        when = when + dt.timedelta(seconds=random.Random(index).randint(10, 120))
        if role == "user":
            run_event({"kind": "started", "prompt": text}, when)
        elif role == "assistant":
            run_event({
                "kind": "model_completed",
                "usage": {
                    "input_tokens": 18_400 + 2_100 * index, "output_tokens": 420 + 60 * index,
                    "cached_tokens": 12_800 + 1_900 * index, "cache_write_tokens": 0,
                    "cache_read_tokens": 12_800 + 1_900 * index, "reasoning_tokens": 180,
                },
                "duration_ms": 3_400,
                "model": session["model"],
            }, when)
            run_event({"kind": "assistant_message_committed", "text": text}, when)
        elif ":" in text.split(" ", 1)[0]:
            call += 1
            name, _, argument = text.partition(":")
            run_event({
                "kind": "assistant_tool_calls_committed",
                "tool_calls": [{
                    "id": f"fc_{call}", "call_id": f"call_{call}", "name": name,
                    "args": json.dumps({"path": argument}),
                }],
            }, when)
        else:
            run_event({
                "kind": "tool_result_batch_committed",
                "results": [{"tool_call_index": 0, "tool_call_id": f"call_{call}", "text": text}],
            }, when)
    session["last_active"] = when
    stamp = session["started"].astimezone(dt.timezone.utc)
    path = home / ".local/share/muse/sessions" / stamp.strftime("%Y/%m/%d") / session_id / "session.jsonl"
    _write_jsonl(path, lines, session)


def _session_turns(session: dict):
    """(role, text, when, tool call index) with the same pacing as the
    other writers."""
    when = session["started"]
    call = 0
    for index, (role, text) in enumerate(session["turns"]):
        when = when + dt.timedelta(seconds=random.Random(index).randint(10, 120))
        is_call = role == "tool" and ":" in text.split(" ", 1)[0]
        if is_call:
            call += 1
        yield role, text, when, call, is_call, index
    session["last_active"] = when


def write_devin(home: Path, session: dict) -> None:
    """One session in Devin's shared `sessions.db`: a `sessions` row plus the
    main chain of `message_nodes`, assistant nodes carrying the per-response
    metrics the usage scanner reads."""
    cwd = PROJECTS[session["project"]]
    session_id = "demo-" + stable_uuid("devin:" + session["project"])[:8]
    database = home / ".local/share/devin/cli/sessions.db"
    database.parent.mkdir(parents=True, exist_ok=True)
    nodes = []
    node_id = 0
    for role, text, when, call, is_call, index in _session_turns(session):
        node_id += 1
        stamp = when.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
        if role == "user":
            message = {"role": "user", "content": text, "metadata": {"is_user_input": True, "created_at": stamp}}
        elif role == "assistant":
            message = {
                "role": "assistant",
                "content": text,
                "metadata": {
                    "created_at": stamp,
                    "request_id": stable_uuid(f"devin-request:{session_id}:{node_id}"),
                    "generation_model": session["model"],
                    "metrics": {
                        "input_tokens": 21_300 + 2_400 * index, "cache_read_tokens": 16_900 + 2_000 * index,
                        "cache_creation_tokens": 0, "output_tokens": 380 + 70 * index,
                    },
                },
            }
        elif is_call:
            name, _, argument = text.partition(":")
            message = {
                "role": "assistant",
                "content": "",
                "tool_calls": [{"id": f"call_{call}", "function": {"name": name, "arguments": json.dumps({"path": argument})}}],
                "metadata": {"created_at": stamp},
            }
        else:
            message = {"role": "tool", "content": text, "tool_call_id": f"call_{call}", "metadata": {"created_at": stamp}}
        nodes.append((node_id, node_id - 1 or None, json.dumps(message, ensure_ascii=False), int(when.timestamp())))
    with sqlite3.connect(database) as db:
        db.executescript(
            "CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, working_directory TEXT NOT NULL, "
            "backend_type TEXT NOT NULL, model TEXT NOT NULL, agent_mode TEXT NOT NULL, created_at INTEGER NOT NULL, "
            "last_activity_at INTEGER NOT NULL, title TEXT, main_chain_id INTEGER, hidden INTEGER NOT NULL DEFAULT 0, "
            "metadata TEXT);"
            "CREATE TABLE IF NOT EXISTS message_nodes (row_id INTEGER PRIMARY KEY AUTOINCREMENT, session_id TEXT NOT NULL, "
            "node_id INTEGER NOT NULL, parent_node_id INTEGER, chat_message TEXT NOT NULL, created_at INTEGER NOT NULL, "
            "metadata TEXT, UNIQUE(session_id, node_id));"
        )
        db.execute(
            "INSERT INTO sessions VALUES (?, ?, 'windsurf', ?, 'default', ?, ?, NULL, ?, 0, NULL)",
            (session_id, cwd, session["model"], int(session["started"].timestamp()),
             int(session["last_active"].timestamp()), node_id),
        )
        db.executemany(
            "INSERT INTO message_nodes (session_id, node_id, parent_node_id, chat_message, created_at) VALUES (?, ?, ?, ?, ?)",
            [(session_id, *node) for node in nodes],
        )


def write_mistral_vibe(home: Path, session: dict) -> None:
    """A Vibe session directory: `messages.jsonl` in OpenAI message shape and
    a `meta.json` whose `stats` hold the session's token totals."""
    cwd = PROJECTS[session["project"]]
    session_id = stable_uuid("vibe:" + session["project"])
    lines = []
    for role, text, when, call, is_call, index in _session_turns(session):
        if role in ("user", "assistant"):
            lines.append({"role": role, "content": text})
        elif is_call:
            name, _, argument = text.partition(":")
            lines.append({
                "role": "assistant", "content": "",
                "tool_calls": [{"id": f"call_{call}", "type": "function",
                                "function": {"name": name, "arguments": json.dumps({"command" if name == "bash" else "path": argument})}}],
            })
        else:
            lines.append({"role": "tool", "content": text, "tool_call_id": f"call_{call}"})
    started = session["started"].astimezone(dt.timezone.utc)
    directory = home / ".vibe/logs/session" / f"session_{started.strftime('%Y%m%d_%H%M%S')}_{session_id[:8]}"
    meta = {
        "session_id": session_id,
        "start_time": started.isoformat(),
        "end_time": session["last_active"].astimezone(dt.timezone.utc).isoformat(),
        "title": None,
        "total_messages": len(lines),
        "environment": {"working_directory": cwd},
        "config": {
            "active_model": "mistral-medium-3.5",
            "models": {"mistral-medium-3.5": {"alias": "mistral-medium-3.5", "name": session["model"], "provider": "mistral"}},
        },
        "stats": {
            "session_prompt_tokens": 64_210, "session_cached_tokens": 41_600,
            "session_completion_tokens": 1_870, "session_cost": 0.0584,
        },
    }
    write_json(directory / "meta.json", meta)
    _write_jsonl(directory / "messages.jsonl", lines, session)


SESSION_WRITERS = {
    "claude-code": write_claude_code,
    "claude-cowork": write_claude_cowork,
    "codex": write_codex,
    "chatgpt-work": write_chatgpt_work,
    "grok-build": write_grok_build,
    "muse-code": write_muse_code,
    "devin": write_devin,
    "mistral-vibe": write_mistral_vibe,
}


# ---------------------------------------------------------------------------
# Fabricated skills
# ---------------------------------------------------------------------------

ALL_APPS = ["codex", "claude", "gemini", "antigravity", "grok", "cursor"]

DEMO_SKILLS = [
    {"name": "agents-sdk", "description": "Build AI agents on Cloudflare Workers using the Agents SDK. Load when creating stateful agents, durable workflows, real-time WebSocket apps, scheduled tasks, MCP servers, chat applications, voice agents, or browser automation.", "apps": ALL_APPS},
    {"name": "cloudflare", "description": "Comprehensive Cloudflare platform skill covering Workers, Pages, storage (KV, D1, R2), AI (Workers AI, Vectorize, Agents SDK), networking (Tunnel, Spectrum), security (WAF, DDoS), and infrastructure-as-code. Biases towards retrieval from Cloudflare docs over pre-trained knowledge.", "apps": ALL_APPS},
    {"name": "cloudflare-email-service", "description": "Send and receive transactional emails with Cloudflare Email Service (Email Sending + Email Routing). Use when building email sending, email routing, Agents SDK email handling, or integrating email into any app.", "apps": ["codex", "claude"]},
    {"name": "code-review", "description": "Run an extremely strict maintainability review for abstraction quality, giant functions, duplicated logic, and naming. Produces a ranked list of findings with the line they anchor to.", "apps": ALL_APPS},
    {"name": "dataviz", "description": "Use before creating any chart, graph, plot or dashboard in any medium. A form heuristic, a colour formula with a runnable validator, mark specs and interaction rules that read as one system in light and dark.", "apps": ["claude", "cursor"]},
    {"name": "docx", "description": "Create, read, edit and manipulate Word documents (.docx) and templates (.dotx): tables of contents, headings, page numbers, tracked changes, comments, and converting content into a polished document.", "apps": ["claude", "codex", "antigravity"]},
    {"name": "durable-objects", "description": "Create and review Cloudflare Durable Objects. Use when building stateful coordination (chat rooms, multiplayer games, booking systems), implementing RPC methods, SQLite storage, alarms, WebSockets, or reviewing DO code for best practices.", "apps": ALL_APPS},
    {"name": "frontend-design", "description": "Guidance for distinctive, intentional visual design when building new UI or reshaping an existing one. Helps with aesthetic direction, typography, and making choices that don't read as templated defaults.", "apps": ["claude", "cursor", "antigravity"]},
    {"name": "gh-address-comments", "description": "Help address review and issue comments on the open GitHub PR for the current branch: fetch the threads, group them by file, apply the change or reply with a reason, and resolve what was handled.", "apps": ["codex", "claude", "grok"]},
    {"name": "harness-dispatch", "description": "Choose a harness and model tier for a sub-task, write a self-contained brief, and hand it to a subagent or an external agent CLI. Covers quota-aware scheduling through Vibe Bar's MCP server with a static priority fallback.", "apps": ALL_APPS},
    {"name": "jupyter-notebook", "description": "Use when the user asks to create, scaffold, or edit Jupyter notebooks (.ipynb): cell structure, kernel selection, outputs, and converting between notebook and script form.", "apps": ["codex", "claude"]},
    {"name": "pdf", "description": "Use when tasks involve reading, creating, or reviewing PDF files where rendering matters: extract text and tables, fill forms, merge and split, annotate, and produce print-ready output.", "apps": ALL_APPS},
    {"name": "playwright", "description": "Use when the task requires automating a real browser from the terminal: navigate, click, fill forms, take screenshots, assert on the DOM, and record traces for flaky tests.", "apps": ["codex", "claude", "cursor"]},
    {"name": "pptx", "description": "Create, read and edit PowerPoint presentations: slide layouts, speaker notes, charts and images, and converting an outline into a deck that follows a template.", "apps": ["claude", "antigravity"]},
    {"name": "release-notes", "description": "Draft release notes from the merged pull requests between two tags. Groups by area, keeps the imperative subject lines, and links every PR; never invents a change that is not in the log.", "apps": ["codex", "claude", "grok"]},
    {"name": "sandbox-sdk", "description": "Build sandboxed applications for secure code execution. Load when building AI code execution, code interpreters, CI/CD systems, interactive dev environments, or executing untrusted code.", "apps": ["codex", "claude"]},
    {"name": "skill-creator", "description": "Create new skills, modify and improve existing skills, and measure skill performance. Use when users want to create a skill from scratch, run evals to test a skill, or optimise a skill's description for better triggering accuracy.", "apps": ALL_APPS},
    {"name": "swift-concurrency-review", "description": "Review Swift code for strict-concurrency correctness: actor isolation, Sendable boundaries, main-actor UI access, and Task lifetimes. Flags each finding with the rule it breaks and the smallest fix.", "apps": ["codex", "claude", "cursor"]},
    {"name": "turnstile-spin", "description": "Set up Cloudflare Turnstile end-to-end in a project: scan the codebase, create the widget via the Cloudflare API, embed it where user requests need bot verification, and wire canonical server-side siteverify.", "apps": ["codex", "claude"]},
    {"name": "vibe-bar", "description": "Ask Vibe Bar about this Mac's AI subscription quota, token usage, spend and local agent sessions over MCP. Quota answers use company names, usage answers use harness names, and the two are never mixed in one list.", "apps": ALL_APPS},
    {"name": "web-perf", "description": "Analyse web performance using the Chrome DevTools MCP: measure Core Web Vitals, record a trace, find the long tasks and layout shifts, and propose the smallest change that moves the metric.", "apps": ["claude", "cursor", "antigravity"]},
    {"name": "workers-best-practices", "description": "Review and author Cloudflare Workers code against production best practices. Load when writing new Workers, reviewing Worker code, configuring wrangler.jsonc, or checking for common anti-patterns.", "apps": ALL_APPS},
    {"name": "wrangler", "description": "Cloudflare Workers CLI for deploying, developing, and managing Workers, KV, R2, D1, Vectorize, Hyperdrive, Workers AI, Containers, Queues, Workflows, Pipelines, and Secrets Store. Load before running wrangler commands.", "apps": ["codex", "claude", "grok"]},
    {"name": "xlsx", "description": "Create, read and edit spreadsheets: formulas, named ranges, pivot-style summaries, conditional formatting, and importing CSV into a workbook that recalculates cleanly.", "apps": ["claude", "codex"]},
]


def skill_markdown(skill: dict) -> str:
    description = skill["description"].replace('"', '\\"')
    return (
        "---\n"
        f"name: {skill['name']}\n"
        f'description: "{description}"\n'
        "---\n\n"
        f"# {skill['name']}\n\n"
        f"{skill['description']}\n\n"
        "## When to use\n\n"
        "Load this skill when the task matches the description above. It is a\n"
        "placeholder body written for Vibe Bar's demo home; the real skill of\n"
        "the same name lives in its own repository.\n"
    )


# ---------------------------------------------------------------------------


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--source", default=str(Path.home()), help="home directory to snapshot (default: ~)")
    # Short on purpose: the demo home hosts ~/.vibebar/mcp.sock, and a Unix
    # socket path is limited to 104 bytes — a checkout deep in a worktree
    # tree would push it over.
    parser.add_argument(
        "--output",
        default="/tmp/vibebar-demo-home",
        help="demo home to write (default: /tmp/vibebar-demo-home)",
    )
    parser.add_argument("--days", type=int, default=45, help="how much history to keep (default: 45)")
    parser.add_argument("--seed", type=int, default=7, help="random seed for the fabricated parts")
    parser.add_argument("--keep", action="store_true", help="do not wipe an existing output directory first")
    parser.add_argument(
        "--memory-only",
        action="store_true",
        help="build only the fabricated memory vault and its binding; read no source store",
    )
    args = parser.parse_args(argv)

    source_home = Path(args.source).expanduser().resolve()
    output_home = Path(args.output).expanduser().resolve()
    if output_home == source_home or source_home in output_home.parents and output_home.name == ".vibebar":
        fail("output must not be the source home")
    if not args.memory_only and not (source_home / ".vibebar").is_dir():
        fail(f"no .vibebar store under {source_home}")
    if output_home.exists() and not args.keep:
        # Only a tree this script built carries the marker. Anything else —
        # an alternate home that happens to have a .vibebar/, a directory
        # given by mistake — is refused rather than wiped.
        if any(output_home.iterdir()) and not (output_home / MARKER_FILE).is_file():
            fail(f"{output_home} exists and was not built by this script; refusing to wipe it")
        shutil.rmtree(output_home)
    output_home.mkdir(parents=True, exist_ok=True)
    os.chmod(output_home, 0o700)

    now = dt.datetime.now(dt.timezone.utc).astimezone()
    if args.memory_only:
        log(build_memory_only(output_home, now, args.seed))
        log(f"demo home ready: {output_home}")
        log(f"  VIBEBAR_DEMO_HOME={output_home}")
        return 0
    builder = Builder(source_home, output_home, args.days, now, args.seed)
    builder.build()
    for line in builder.report:
        log(line)
    log(f"demo home ready: {output_home}")
    log(f"  VIBEBAR_DEMO_HOME={output_home}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
