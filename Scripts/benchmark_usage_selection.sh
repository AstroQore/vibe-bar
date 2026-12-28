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
} > "$dir/Benchmark.swift"
package=$(basename "$PWD" | tr -c "a-zA-Z0-9_\n" "_")
swiftc -Xcc -fmodule-map-file=.build/out/Intermediates.noindex/GeneratedModuleMaps/CZstd.modulemap \
    -target "$(uname -m)-apple-macosx26.0" -O -parse-as-library -package-name "$package" \
    -I "$bin" "$dir/Benchmark.swift" "$bin"/*.o \
    -lsqlite3 -lz -o "$dir/benchmark"
for bundle in "$bin"/*.bundle; do ln -s "$PWD/$bundle" "$dir/"; done
VIBEBAR_LARGE_SELECTION=1 "$dir/benchmark"
