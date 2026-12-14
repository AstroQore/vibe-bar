#!/usr/bin/env python3
"""Import explicit Grok Usage & Billing chart exports, never browser data."""
import argparse
import csv
from datetime import date
from decimal import Decimal
import hashlib
import io
import json
import os
from pathlib import Path
import tempfile


def read_chart(path, workspace):
    if path.stat().st_size > 8 * 1024 * 1024:
        raise ValueError("oversized input")
    reader = csv.DictReader(io.StringIO(path.read_text(encoding="utf-8-sig")))
    if reader.fieldnames != ["period_start", "period_end", "product", "usd", "tokens"]:
        raise ValueError("Select Group by Product, interval Day, then export the chart CSV")
    rows = {}
    for row in reader:
        day = date.fromisoformat(row["period_start"]).isoformat()
        product = row["product"].strip()
        if row["period_end"] != day or product not in {
            "Cursor", "Grok Build", "Grok Bot", "Chat", "Voice", "Imagine", "API", "Bugbot"
        }:
            raise ValueError("unsupported interval or product")
        amount = Decimal(row["usd"])
        tokens = int(row["tokens"])
        if not (0 <= tokens <= 10**12 and amount.is_finite() and 0 <= amount <= 10**7):
            raise ValueError("invalid usage")
        entry = dict(workspace=workspace, day=day, product=product, tokens=tokens,
                     chargedMicros=int(round(amount * 1_000_000)))
        if rows.setdefault((day, product), entry) != entry:
            raise ValueError("conflicting duplicate rows in a single export")
    if not rows:
        raise ValueError("no chart rows")
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workspace", required=True, help="Same stable, non-secret label on every Mac for this workspace")
    parser.add_argument("--directory", type=Path, default=Path.home()/".vibebar"/"grok_usage")
    parser.add_argument("charts", type=Path, nargs="+", help="Newest export last")
    args = parser.parse_args()
    if not args.workspace.strip():
        parser.error("workspace label cannot be empty")
    digest = hashlib.sha256(("grok-chart-v1:" + args.workspace.strip()).encode()).hexdigest()
    out = args.directory / (digest + ".json")
    if args.directory.is_symlink() or out.is_symlink():
        parser.error("refusing symlink")
    prior = json.loads(out.read_bytes()) if out.exists() else []
    if not isinstance(prior, list) or any(x["workspace"] != digest for x in prior):
        parser.error("unexpected archive")
    rows = {(x["day"], x["product"]): x for x in prior}
    for chart in args.charts:
        rows.update(read_chart(chart, digest))
    data = json.dumps([rows[k] for k in sorted(rows)], sort_keys=True, separators=(",", ":")).encode()
    if len(data) > 8 * 1024 * 1024:
        parser.error("archive is too large")
    if not out.exists() or out.read_bytes() != data:
        args.directory.mkdir(parents=True, mode=0o700, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=args.directory, delete=False) as tmp:
            tmp.write(data)
            tmp.flush()
            os.fsync(tmp.fileno())
        os.replace(tmp.name, out)
    print(len(rows), "product days,", sum(x["tokens"] for x in rows.values()), "tokens")


if __name__ == "__main__":
    main()
