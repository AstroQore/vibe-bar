"""Run after swift build. Only the invalid payload reaches the installed-style
entry point. Valid input uses the same receiver compiled with a fixture home.
"""
import concurrent.futures
import fcntl
import json
import os
from pathlib import Path
import signal
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import time
import uuid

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
    settings = store / "settings.json"
    def setting(private):
        return json.dumps({"grokDesktopHookEnabled": True, "costData": {"privacyModeEnabled": private}})
    settings.write_text(setting(False))
    (home / ".grok/agent-host-daemon/sessions/fixture").mkdir(parents=True)
    main = home / "main.swift"
    main.write_text(r"""import Darwin
import Foundation
signal(SIGPIPE, SIG_IGN)
let home = CommandLine.arguments[1]
let store = URL(fileURLWithPath: home).appendingPathComponent(".vibebar")
let settings = store.appendingPathComponent("settings.json")
func save(_ privateMode: Bool) throws {
    let value = ["grokDesktopHookEnabled": true, "costData": ["privacyModeEnabled": privateMode]] as [String: Any]
    try JSONSerialization.data(withJSONObject: value).write(to: settings, options: .atomic)
}
func crash() -> Never {
    kill(getpid(), SIGKILL)
    fatalError("SIGKILL returned")
}
switch CommandLine.arguments.dropFirst(2).first {
case "scan":
    var position: Int64 = 0
    repeat {
        let page = GrokDesktopHook.pending(home: home, after: position)
        for record in page.records { print(record.turn.generation_id) }
        position = page.next
    } while position != 0
case "stale-commit":
    let epoch = GrokDesktopHook.epoch(home)
    _ = Darwin.write(STDOUT_FILENO, "ready\n", 6)
    guard readLine() != nil else { exit(1) }
    do {
        try GrokDesktopHook.commit(home: home, epoch: epoch) {}
        exit(1)
    } catch is CancellationError {
        exit(0)
    }
case "resume":
    guard let operation = GrokDesktopHook.beginPrivacy(home: home),
          GrokDesktopHook.erase(home: home, onlyWhilePrivate: true),
          GrokDesktopHook.finishPrivacy(home: home, operation: operation, persistDisabled: {
              (try? save(false)) != nil
          }) else { exit(1) }
case "marker-failure":
    guard GrokDesktopHook.beginPrivacy(home: home) == nil else { exit(1) }
case let phase?:
    guard let operation = GrokDesktopHook.beginPrivacy(home: home) else { exit(1) }
    if phase == "marker" { crash() }
    if phase == "settings-failed" {
        guard chmod(store.path, 0o500) == 0 else { exit(1) }
        do { try save(true); exit(1) } catch { crash() }
    }
    try save(true)
    if phase == "settings" { crash() }
    guard GrokDesktopHook.erase(home: home, onlyWhilePrivate: true) else { exit(1) }
    if phase == "erased" { crash() }
    _ = GrokDesktopHook.finishPrivacy(home: home, operation: operation) {
        do { try save(false) } catch { exit(1) }
        crash()
    }
    exit(1)
case nil:
    exit(GrokDesktopHook.run(home: home))
}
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
    queued = list(store.glob("*.queued-*"))
    assert len({json.loads(p.read_bytes())["source"] for p in queued}) == 32
    queued[0].rename(store / "grok_desktop.sqlite3.reserve-0")

    marker = store / "grok_desktop.private"
    authority = store / "grok_desktop.consent"

    def scan():
        result = subprocess.run([probe, home, "scan"], capture_output=True, text=True, check=True)
        return result.stdout.splitlines()

    assert len(scan()) == 63
    print("Verified 31 SQLite turns and 32 queued turns, including legacy reserve import.")

    # Persisted snapshot at a kill immediately after revocation, before the
    # marker rename. An independent process must deny the pre-upgrade setting.
    os.truncate(authority, 0)
    stop("denied-after-revocation")
    assert not scan()
    subprocess.run([probe, home, "resume"], check=True)

    for phase in ["marker", "settings-failed", "settings", "erased", "settings-off"]:
        result = subprocess.run([probe, home, phase])
        if phase == "settings-failed":
            store.chmod(0o700)
            assert json.loads(settings.read_text())["costData"]["privacyModeEnabled"] is False
        assert result.returncode == -signal.SIGKILL, phase
        assert marker.exists(), phase
        if phase == "settings":
            # One unlink completed and another pre-discard envelope remains.
            (store / "grok_desktop.sqlite3").unlink(missing_ok=True)
            (store / f"grok_desktop.sqlite3.writing-{uuid.uuid4()}").write_text("{")
        if phase == "settings-off":
            # Resume had rotated its generation but had yet to unlink.
            authority.write_text(str(uuid.uuid4()).upper())
        stop(f"denied-{phase}")
        assert not scan(), phase
        subprocess.run([probe, home, "resume"], check=True)
        assert not marker.exists(), phase
        stop(f"allowed-{phase}")
        assert scan() == [f"allowed-{phase}"], phase
    print("Verified 5 SIGKILL cuts plus persisted cut-point states and immediate resume.")

    with subprocess.Popen([probe, home, "stale-commit"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True) as stale:
        assert stale.stdout.readline() == "ready\n"
        subprocess.run([probe, home, "resume"], check=True)
        stale.communicate("\n", timeout=3)
        assert stale.returncode == 0
    print("Verified a pre-discard epoch cannot commit after another process resumes.")

    marker.mkdir()
    fd = os.open(store, os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        subprocess.run([probe, home, "marker-failure"], check=True, timeout=3)
    finally:
        os.close(fd)
    marker.rmdir()
    assert authority.read_bytes() == b""
    stop("denied-marker-failure")
    assert not scan()
    subprocess.run([probe, home, "resume"], check=True)
    print("Verified persistent revocation when marker replacement fails under maintenance contention.")

    for cycle in range(8):
        first = 1000 + 160 * cycle
        ids = list(range(first, first + 160))
        # Hold the maintenance lock while a whole burst is delivered.
        fd = os.open(store, os.O_RDONLY)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            with concurrent.futures.ThreadPoolExecutor(max_workers=12) as pool:
                list(pool.map(stop, ids[:80]))
        finally:
            os.close(fd)
        # Let independent scanner processes import while the next burst writes.
        with concurrent.futures.ThreadPoolExecutor(max_workers=12) as pool:
            workers = [pool.submit(scan) for _ in range(3)]
            list(pool.map(stop, ids[80:]))
            for worker in workers:
                worker.result()
        observed = scan()
        assert sorted(observed) == sorted(map(str, ids)), (cycle, len(observed))
        subprocess.run([probe, home, "resume"], check=True)
    print("Verified 1,280 distinct turns across 8 concurrent maintenance cycles.")
