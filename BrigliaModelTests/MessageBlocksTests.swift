import XCTest

/// (Build 8) the reading of a reply's Markdown for the chat.
final class MessageBlocksTests: XCTestCase {
    func testEveryKindOfBlockInOrder() {
        let text = """
        # Title
        First line
        and the same paragraph.

        - one
        * two
        • three

        1. first
        2. second

        ```swift
        let a = 1

          indented
        ```
        End.
        """
        XCTAssertEqual(MessageBlock.parse(text), [
            .heading("Title"), .paragraph("First line and the same paragraph."), .bullets(["one", "two", "three"]),
            .numbered(["first", "second"]), .code("let a = 1\n\n  indented"), .paragraph("End."),
        ])
    }

    func testAnUnclosedCodeBlockKeepsItsLines() {
        XCTAssertEqual(MessageBlock.parse("Look:\n```\nline"), [.paragraph("Look:"), .code("line")])
        XCTAssertEqual(MessageBlock.parse(""), [])
    }

    func testInlineSignsAreReadNotShown() {
        let read = MessageBlock.inline("**Bold** and `code` at [site](https://example.com)")
        XCTAssertEqual(String(read.characters), "Bold and code at site")
        XCTAssertEqual(read.runs.compactMap(\.link), [URL(string: "https://example.com")!])
    }
}
