"""Run after swift build. Only the invalid payload reaches the installed-style
entry point. Valid input uses the same receiver compiled with a fixture home.
"""
import concurrent.futures
import json
from pathlib import Path
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import time

root = Path(__file__).resolve().parents[1]
binary = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else root / ".build/debug/VibeBarHook"


def measure(command, data):
    start = time.perf_counter()
    result = subprocess.run(command, input=data, capture_output=True, check=True)
    elapsed = 1000 * (time.perf_counter() - start)
    assert result.stdout == b"{}\n"
    return elapsed


def report(label, samples):
    print(f"{label} n={len(samples)} first={samples[0]:.2f} "
          f"median={statistics.median(samples):.2f} "
          f"p95={sorted(samples)[int(len(samples)*.95)]:.2f} max={max(samples):.2f} ms")


label = binary.relative_to(root) if binary.is_relative_to(root) else binary.name
report(f"{label}, empty object", [measure([binary, "--cursor-hook"], b"{}") for _ in range(31)])
with tempfile.TemporaryDirectory() as directory:
    home = Path(directory)
    store = home / ".vibebar"
    store.mkdir()
    (store / "settings.json").write_text(json.dumps({
        "grokDesktopHookEnabled": True, "costData": {"privacyModeEnabled": False}
    }))
    (home / ".grok/agent-host-daemon/sessions/fixture").mkdir(parents=True)
    main = home / "main.swift"
    main.write_text("""import Darwin
signal(SIGPIPE, SIG_IGN)
exit(GrokDesktopHook.run(home: CommandLine.arguments[1]))
""")
    probe = home / "probe"
    subprocess.run(["swiftc", "-Onone", "-g", "-package-name", "VibeBar",
                    *sorted((root / "Sources/VibeBarLocalKit").glob("*.swift")),
                    main, "-o", probe], check=True)

    def stop(i):
        data = json.dumps(dict(cursor_version="headless", input_tokens=12, output_tokens=2,
                               cache_read_tokens=1, cache_write_tokens=0, conversation_id="fixture",
                               generation_id=str(i), status="completed", hook_event_name="stop")).encode()
        return measure([probe, home], data)

    report("Fixture, valid stop", [stop(i) for i in range(31)])
    db = sqlite3.connect(store / "grok_desktop.sqlite3")
    assert db.execute("SELECT count(*) FROM inbox").fetchone()[0] == 31
    db.execute("BEGIN EXCLUSIVE")
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        report("Fixture, locked, 8 workers", list(pool.map(stop, range(31, 63))))
    db.rollback()
    db.close()
    slots = list(store.glob("*.reserve-*"))
    assert len({json.loads(p.read_bytes())["source"] for p in slots}) == 32
    print("Verified 31 committed generations and 32 distinct reserve records.")
