import XCTest

/// Codex's review of the app's fifth slice, round 1, R10:
/// what a file's row says is what is true of it. (Pure: these functions
/// came with the round, so they have no old code; the screens used the
/// inline decision in `LiveLink` before, which said "Receiving…" for every
/// file without bytes and "Not accepted by your computer" for a file the
/// computer never saw.)
final class SliceFiveRoundOneModelTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/tmp/x")

    /// An incoming file without bytes says "Receiving…" only in the live
    /// chat; in a chat no longer connected, "not received".
    func testIncomingFileStates() {
        XCTAssertEqual(FileShown.incoming(code: nil, kept: nil, live: true), .receiving)
        XCTAssertEqual(FileShown.incoming(code: nil, kept: nil, live: false), .notReceived)
        XCTAssertEqual(FileShown.incoming(code: nil, kept: url, live: false), .kept(url))
        XCTAssertEqual(FileShown.incoming(code: "unreceived-expired", kept: nil, live: true), .unreceived("expired"))
        XCTAssertEqual(FileShown.incoming(code: "unreceived-corrupt", kept: nil, live: false), .unreceived("corrupt"))
        // A code that is not a reception code is not one.
        XCTAssertEqual(FileShown.incoming(code: "unsent", kept: nil, live: true), .receiving)
    }

    /// A file the phone could not offer is not "refused by the computer".
    func testOutgoingFileTooLargeForTheRelaysIsNotARefusal() {
        XCTAssertEqual(FileShown.outgoing(.refused, code: "too_large_for_relays"), .notSentTooLarge)
        XCTAssertEqual(FileShown.outgoing(.refused, code: "stale"), .refused)
        // Nor is one whose upload didn't finish, or the text that belongs to it.
        XCTAssertEqual(FileShown.outgoing(.refused, code: ChatRow.notUploaded), .notUploaded)
        XCTAssertEqual(FileShown.outgoing(.seen, code: nil), .seen)
    }

    /// Both languages have every file outcome's words.
    func testFileWordsAreInItalian() throws {
        let keys = [
            "Receiving…", "This file could not be received.", "This file was not received.", "This file is empty and cannot be sent.",
            "This file is larger than 50 MB and cannot be sent.", "Not sent: too large without a file host", "The files could not be sent. Try again.",
            "Not sent: the upload didn't finish",
            "No connection. Your files are still here. Send them again when you're back online.",
            "No connection. Your voice note is still here. Send it again when you're back online.",
        ]
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Briglia/it.lproj/Localizable.strings")
        let table = try XCTUnwrap(NSDictionary(contentsOf: path) as? [String: String], "the Italian table cannot be read at \(path.path)")
        for key in keys {
            XCTAssertNotNil(table[key], "no Italian for \"\(key)\"")
            XCTAssertNotEqual(table[key], key, "the Italian for \"\(key)\" is the English")
        }
    }
}
