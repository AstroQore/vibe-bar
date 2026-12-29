"""Compile historical SyncKit sources, then feed them signed synthetic records."""
import pathlib
import re
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
tests = root / "Tests/VibeBarCoreTests"
source = (tests / "DeviceSyncUsageSummaryTests.swift").read_text()


def section(start, end):
    i = source.index(start)
    return source[i:source.index(end, i)]


# Share only test builders. Parsing, decryption, head validation and SQLite
# application all come from the selected historical revision.
fixture = """import Foundation
import XCTest
import zlib
@testable import VibeBarSyncKit
""" + section("final class DeviceSyncUsageSummaryTests", "    private func fixture") + section(
    "    private func roster", "    private func configured"
) + section("    private func parts", "    private var costDay")
fixture = fixture.replace("SyncCollection.usageSummary", '"usage-summary"')
fixture = fixture.replace("collection == summary && raw.count > SyncCollection.usageDayPayloadLimit",
                          'collection == summary || payload["kind"] == .string("usage_legacy_hour")')
fixture = fixture.replace("SyncJoinRole.viewerGrants.filter { names.contains($0.key) }",
                          'SyncJoinRole.viewerGrants.filter { names.contains($0.key) }.merging([summary: .read]) { _, new in new }')
fixture += """
    func testCoexistence() async throws {
        for role in [SyncDeviceKind.full, .source] {
        let (pin, identity, viewer) = try roster(["device", "usage", summary], includeReader: true, readerKind: role)
        let receiver = try XCTUnwrap(viewer)
        let store = SyncStore(directory: try root())
        let json = try SyncJSON.decode(Data(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().appendingPathComponent("vector.json")))
        let claim = try XCTUnwrap(json["payloads"]?["usage_summary_authority"])
        let legacy = try XCTUnwrap(json["payloads"]?["usage_legacy_hour"])
        let stats = try parts(summary, number: 1, payloads: [claim], pin: pin, identity: identity)
        let mixed = try parts("usage", number: 1, payloads: [usageHour, legacy], pin: pin, identity: identity)
        let later = try parts("usage", number: 2, payloads: [usageHour], previous: mixed.0,
                              retained: mixed.1, pin: pin, identity: identity)
        for (offset, batch) in [stats, mixed, later].enumerated() {
            try await apply(batch, store: store, pin: pin, sequence: Int64(offset + 1)) { try receiver.decrypt($0) }
            let head = try await store.head(batch.0.scope, phase: .visible)
            XCTAssertEqual(head?.checkpoint, batch.0.checkpoint)
        }
        let summaryRows = try await store.visible(owner: owner, collection: summary)
        let usageRows = try await store.visible(owner: owner, collection: "usage")
        XCTAssertTrue(usageRows.contains(usageHour))
        XCTAssertEqual(usageRows.contains(legacy), EXPECT_KNOWN)
        XCTAssertEqual(summaryRows.contains(claim), EXPECT_KNOWN)
        XCTAssertEqual(SyncRecord.known(summary), EXPECT_KNOWN)
        print("COMPAT role=\\(role.rawValue) summary=1 usage=2 decoded=\\(usageRows.count) summaryRows=\\(summaryRows.count)")
        }
    }
}
"""
for revision, known in [("v1.12.1-dev.124", False), ("a9feea366350c9851d4d1d2389e6204048f13424", False),
                        ("v26.1228.2-dev.133", True)]:
    subprocess.run(["df", "-h", "/"], check=True)
    if int(subprocess.check_output(["df", "-k", "/"]).splitlines()[-1].split()[3]) < 6291456:
        raise SystemExit("Insufficient disk space")
    with tempfile.TemporaryDirectory(dir=root, prefix=".compat-") as tmp:
        pkg = pathlib.Path(tmp)
        archive = subprocess.check_output(["git", "archive", revision, "Sources/VibeBarSyncKit"], cwd=root)
        subprocess.run(["tar", "-xf", "-"], cwd=pkg, input=archive, check=True)
        manifest = subprocess.check_output(["git", "show", revision + ":Package.swift"], cwd=root, text=True)
        dependency = re.search(r'\.package\(url: "[^"]+/vibe-bar-i18n.git", exact: "[^"]+"\)', manifest)[0]
        (pkg / "Package.swift").write_text("""// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "Compatibility", platforms: [.macOS(.v26)],
    dependencies: [""" + dependency + """],
    targets: [
        .target(name: "VibeBarSyncKit", dependencies: [.product(name: "VibeBarLocalization", package: "vibe-bar-i18n")], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "CompatibilityTests", dependencies: ["VibeBarSyncKit"], exclude: ["vector.json"], swiftSettings: [.swiftLanguageMode(.v5)])
    ])
""")
        suite = pkg / "Tests/CompatibilityTests"
        suite.mkdir(parents=True)
        (suite / "vector.json").write_bytes((tests / "Fixtures/device-sync-v2/usage-summary.json").read_bytes())
        (suite / "Compatibility.swift").write_text(fixture.replace("EXPECT_KNOWN", str(known).lower()))
        print("Testing", revision, flush=True)
        subprocess.run(["swift", "test", "--filter", "testCoexistence"], cwd=pkg, check=True)
