#!/bin/bash
# Run just the synthetic benchmark against optimized modules. The general
# test suite imports DEBUG-only fixtures unavailable in a release build.
set -euo pipefail
cd "$(dirname "$0")/.."
bin=.build/release
dir=$(mktemp -d .build/selection.XXXXXX)
trap 'rm -rf "$dir"' EXIT
tests=Tests/VibeBarCoreTests
{
    sed '/^enum UPF {/,$!d; /^}/q' "$tests/UsageProjection/UsageProjectionFixtures.swift"
    echo '@testable import VibeBarCore'
    echo 'import Foundation'
} > "$dir/Fixtures.swift"
source=Scripts/UsageSelectionBenchmark.swift
if [[ ${WRITERS_ONLY:-0} == 1 ]]; then
    source="$dir/Benchmark.swift"
    {
        echo '@main enum Benchmark {'
        sed -n '/^    func testCustomSelectionHistoryBenchmark()/,/^    }$/p' "$tests/DeviceSyncQueryTests.swift" |
            sed 's/func testCustomSelectionHistoryBenchmark()/static func main()/'
        echo '}'
    } > "$dir/body"
    {
        echo '@testable import VibeBarCore'
        echo 'import Foundation'
        echo 'func XCTAssertEqual<T: Equatable>(_ a: T, _ b: T) { precondition(a == b) }'
        echo 'func XCTAssertNotEqual<T: Equatable>(_ a: T, _ b: T) { precondition(a != b) }'
        echo 'func XCTAssertTrue(_ a: Bool) { precondition(a) }'
        echo 'func XCTAssertFalse(_ a: Bool) { precondition(!a) }'
        echo 'func XCTAssertNotNil<T>(_ a: T?) { precondition(a != nil) }'
        cat "$dir/body"
    } > "$source"
fi
package=$(basename "$PWD" | tr -c "a-zA-Z0-9_\n" "_")
swiftc -Xcc -fmodule-map-file=.build/out/Intermediates.noindex/GeneratedModuleMaps/CZstd.modulemap \
    -target "$(uname -m)-apple-macosx26.0" -O -parse-as-library -package-name "$package" \
    -I "$bin" "$dir/Fixtures.swift" "$source" "$bin"/*.o \
    -lsqlite3 -lz -o "$dir/benchmark"
for bundle in "$bin"/*.bundle; do ln -s "$PWD/$bundle" "$dir/"; done
if [[ ${WRITERS_ONLY:-0} == 1 ]]; then
    VIBEBAR_LARGE_SELECTION=1 "$dir/benchmark"
    exit
fi
for days in ${DAYS:-400 730}; do
    for scenario in ${SCENARIOS:-array sqlite early legacy}; do
        root=$(mktemp -d "$dir/store.XXXXXX")
        if [[ $scenario != array ]]; then "$dir/benchmark" "$scenario" "$days" "$root" seed; fi
        "$dir/benchmark" "$scenario" "$days" "$root"
        if [[ $days == 400 && ${RUN_HOUR:-0} == 1 ]]; then
            # Restore the original input after the single-change benchmark.
            if [[ $scenario != array ]]; then
                sqlite3 "$root/sync.sqlite3" "DELETE FROM usage_remote_events WHERE wire_id='new'"
            fi
            SELECTION_HOUR=1 "$dir/benchmark" "$scenario" "$days" "$root"
        fi
        rm -rf "$root"
    done
done
