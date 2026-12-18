import XCTest

/// Codex's review of the app's fifth slice, round 2, RR2:
/// a file the host could not keep durably yet says so (pure: new with the
/// round; synchronous, plain assertions).
final class SliceFiveRoundTwoModelTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/tmp/x")

    func testFileNotSavedYetIsShownAsSuch() {
        // A name visible in the vault is not "kept" while the host still tries to make it durable.
        XCTAssertEqual(FileShown.incoming(code: nil, kept: url, live: true, unsaved: true), .notSavedYet)
        XCTAssertEqual(FileShown.incoming(code: nil, kept: nil, live: true, unsaved: true), .notSavedYet)
        XCTAssertEqual(FileShown.incoming(code: nil, kept: url, live: true, unsaved: false), .kept(url))
        // A settled decision still wins; an archive is not being saved.
        XCTAssertEqual(FileShown.incoming(code: "unreceived-corrupt", kept: nil, live: true, unsaved: true), .unreceived("corrupt"))
        XCTAssertEqual(FileShown.incoming(code: nil, kept: nil, live: false, unsaved: true), .notReceived)
    }

    func testNotSavedYetWordsAreInItalian() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Briglia/it.lproj/Localizable.strings")
        let table = try XCTUnwrap(NSDictionary(contentsOf: path) as? [String: String])
        let key = "Not saved on this phone yet. Trying again."
        XCTAssertNotNil(table[key])
        XCTAssertNotEqual(table[key], key)
    }
}
