#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
export VIBEBAR_SCAN_BENCHMARK_HOME
VIBEBAR_SCAN_BENCHMARK_HOME="$(mktemp -d "${TMPDIR:-/tmp}/vibebar-scan.XXXXXX")"
trap 'rm -rf "$VIBEBAR_SCAN_BENCHMARK_HOME"' EXIT
export VIBEBAR_TEST_IGNORE_PRICING_CACHE=1

# The optional directory receives small JSON snapshots for cross-revision
# comparison. Logs and caches always stay in the temporary home.
swift test --filter ScanCacheMemoryBenchmarkTests
if [[ $# -eq 1 ]]; then
    mkdir -p "$1"
    cp "$VIBEBAR_SCAN_BENCHMARK_HOME/"{full,incremental}.json "$1"
fi
