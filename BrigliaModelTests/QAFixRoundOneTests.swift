import XCTest

/// Codex's review of the QA-fix round, round 1 (at 3a80718), in the model.
final class QAFixRoundOneTests: XCTestCase {
    /// The app's Italian table, read from the sources the test was built from.
    private func italian() -> [String: String] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("Briglia/it.lproj/Localizable.strings")
        guard let data = try? Data(contentsOf: url),
              let table = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String] else {
            XCTFail("the Italian table could not be read at \(url.path)"); return [:]
        }
        return table
    }

    /// QF15 (R1). "never succeeded yet" and "stale (last success …)" are
    /// about successful checks: a check may have been tried and failed (the
    /// computer keeps lastSuccess when a fetch fails). The app's words must
    /// not say no check was made, in English or in Italian.
    func testUpdateWordsKeepSuccessfulChecks() {
        let never = RemoteMapping.updateLine("update check: never succeeded yet")
        let stale = RemoteMapping.updateLine("update check stale (last success 3d ago)")
        XCTAssertFalse(never.available)
        XCTAssertFalse(stale.available)
        for (name, line) in [("never", never.text), ("stale", stale.text)] {
            XCTAssertTrue(line.lowercased().contains("successful"), "\(name): \"\(line)\" does not say the check that is missing is a successful one")
        }
        XCTAssertNotEqual(never.text, "Not checked for updates yet.", "says no check was made")
        XCTAssertNotEqual(stale.text, "Updates have not been checked recently.", "says no recent check was made")
        let table = italian()
        for key in [never.text, stale.text] {
            guard let value = table[key] else { XCTFail("no Italian for \"\(key)\""); continue }
            XCTAssertTrue(value.contains("riuscit"), "IT for \"\(key)\": \"\(value)\" does not say the check that is missing is a successful one")
        }
    }
}
