import BrigliaLink
import Foundation
import XCTest

/// Runs BrigliaLink's own self-check (the same checks `briglia
/// __phonelink-selftest` runs in the CLI) on whatever platform this test
/// bundle is built for: macOS with `swift test`, the iOS simulator with
/// `xcodebuild test`. The vector files are the snapshot's, byte for byte;
/// the library pins their SHA-256 and refuses a file that differs.
final class SelfCheckTests: XCTestCase {
    /// As the CLI's host does (`PhoneLinkSelftest`): the bytes of every
    /// pinned file, and every other file of the directory by name only,
    /// so the `pins` group can refuse a file nobody pinned. Dot files are
    /// not vector files.
    static func vectorFiles() throws -> [String: [UInt8]] {
        let directory = try XCTUnwrap(Bundle.module.url(forResource: "Vectors", withExtension: nil), "the Vectors directory is not in the test bundle")
        var files: [String: [UInt8]] = [:]
        for name in BrigliaLinkSelfCheck.vectorFileNames {
            if let data = try? Data(contentsOf: directory.appendingPathComponent(name)) { files[name] = Array(data) }
        }
        // Throws when the directory cannot be listed: that is the host's
        // own check ("the vector directory can be listed").
        for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
        where files[name] == nil && !name.hasPrefix(".") {
            files[name] = []
        }
        return files
    }

    func testEveryGroupPasses() throws {
        let files = try Self.vectorFiles()
        for name in BrigliaLinkSelfCheck.vectorFileNames {
            XCTAssertNotNil(files[name], "vector file \(name) is missing")
        }
        let legacyGroups = [
            ("pins", 7), ("primitives", 42), ("bip340", 50), ("nip44", 189),
            ("json", 62), ("events", 118), ("messages", 45), ("giftwrap", 49),
            ("limits", 16), ("examples", 13), ("cross", 80), ("wire", 81),
            ("envelope", 70), ("control", 152), ("chunks", 25), ("pairing", 63),
            ("intake", 15), ("outgoing", 58), ("incoming", 68), ("sessions", 29),
            ("unnumbered", 30), ("losses", 94), ("relay", 28), ("restart", 9),
            ("removal", 50), ("files", 34), ("relays", 5), ("presence", 4),
        ]
        let newGroups = [
            ("directory", 32), ("operations", 41), ("picker", 20), ("delegation", 86),
        ]
        XCTAssertEqual(BrigliaLinkSelfCheck.groups, (legacyGroups + newGroups).map { $0.0 })

        let wireAdditions = [("RW37 ", 10), ("RW38 ", 9), ("RW39 ", 1), ("RW40 ", 1)]
        var fullTotal = 1 // Include the host's directory listing.
        var failed: [String] = []
        func run(_ groups: [(String, Int)]) -> Int {
            var count = 0
            for (group, expectedCount) in groups {
                let allChecks = BrigliaLinkSelfCheck.run(group: group, files: files)
                fullTotal += allChecks.count
                let bad = allChecks.filter { !$0.ok }
                failed += bad.map { "\(group): \($0.name) \($0.detail)" }
                print("BRIGLIALINK-SELFCHECK group=\(group) checks=\(allChecks.count) failed=\(bad.count)")

                // Separate the additions only for the original snapshot counts.
                var checks = allChecks
                for (prefix, expected) in wireAdditions {
                    let matches = allChecks.filter { $0.name.hasPrefix(prefix) }
                    XCTAssertEqual(matches.count, group == "wire" ? expected : 0, "group \(group) prefix \(prefix)")
                    for check in matches {
                        XCTAssertTrue(check.ok, "\(group): \(check.name) \(check.detail)")
                    }
                    if group == "wire" {
                        checks.removeAll { $0.name.hasPrefix(prefix) }
                    }
                }
                if group == "wire" {
                    XCTAssertEqual(allChecks.count - checks.count, 21)
                    XCTAssertEqual(allChecks.count, 102)
                }
                XCTAssertFalse(checks.isEmpty, "group \(group) ran no check")
                XCTAssertEqual(checks.count, expectedCount, "group \(group)")
                count += checks.count
            }
            return count
        }

        // The host's own check, counted as the CLI counts it.
        var total = 1
        total += run(legacyGroups)
        let newTotal = run(newGroups)
        let combinedTotal = total + newTotal
        print("BRIGLIALINK-SELFCHECK total=\(fullTotal) failed=\(failed.count)")
        XCTAssertEqual(fullTotal, 1_687)
        XCTAssertTrue(failed.isEmpty, failed.joined(separator: "\n"))
        // The CLI host reports 1,487 checks for the accepted snapshot
        // (`af12af59`, C2). The previous total of 1,482 already included
        // the host's vector directory listing check. C2 adds five
        // `updates:` checks in the `unnumbered` group.
        XCTAssertEqual(total, 1_487)
        XCTAssertEqual(newTotal, 179)
        XCTAssertEqual(combinedTotal, 1_666)
    }
}
