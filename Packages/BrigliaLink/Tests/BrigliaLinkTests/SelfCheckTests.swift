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
        // The host's own check, counted as the CLI counts it.
        var total = 1
        var failed: [String] = []
        for group in BrigliaLinkSelfCheck.groups {
            let checks = BrigliaLinkSelfCheck.run(group: group, files: files)
            XCTAssertFalse(checks.isEmpty, "group \(group) ran no check")
            total += checks.count
            let bad = checks.filter { !$0.ok }
            failed += bad.map { "\(group): \($0.name) \($0.detail)" }
            print("BRIGLIALINK-SELFCHECK group=\(group) checks=\(checks.count) failed=\(bad.count)")
        }
        print("BRIGLIALINK-SELFCHECK total=\(total) failed=\(failed.count)")
        XCTAssertTrue(failed.isEmpty, failed.joined(separator: "\n"))
        // The CLI host reports 1,487 checks for the accepted snapshot
        // (`af12af59`, C2). The previous total of 1,482 already included
        // the host's vector directory listing check. C2 adds five
        // `updates:` checks in the `unnumbered` group.
        XCTAssertEqual(total, 1_487)
    }
}
