import XCTest

/// (Build 8) the day between the messages and over the chat while it is
/// scrolled, on the sample chat; and the reader who stays in place.
final class DayLabelSceneTests: XCTestCase {
    private let app = XCUIApplication()

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
        super.tearDown()
    }

    private func probe() -> [String: String] {
        scrollFields(app.descendants(matching: .any).matching(identifier: "chat.scrollProbe").firstMatch.label)
    }
    private func number(_ key: String, _ fields: [String: String]) throws -> Double {
        try XCTUnwrap(fields[key].flatMap(Double.init), "Missing \(key) in \(fields)")
    }

    private func launch(_ arguments: [String], language: String = "en") {
        continueAfterFailure = false
        app.launchArguments = ["-link", "demo", "-screen", "chat", "-state", "idle", "-AppleLanguages", "(\(language))",
                               "-AppleLocale", language == "it" ? "it_IT" : "en_US", "-demoDays", "YES"] + arguments
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "chat.scrollProbe").firstMatch.waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 1.5)
    }

    private func keep(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// 135 rows, 25 a day: the last 60 are of three days.
    func testEachDayOnceAboveItsFirstMessage() throws {
        launch(["-demoLongHistory", "14", "-demoNumberedRows", "YES"])
        XCTAssertEqual(probe()["day"], "-", "a day floats over a chat nobody scrolled")
        XCTAssertEqual(app.staticTexts.matching(identifier: "Today").count, 1)
        XCTAssertEqual(app.staticTexts.matching(identifier: "Yesterday").count, 1)
        for (day, first) in [("Today", 110), ("Yesterday", 85)] {
            let label = app.staticTexts[day].frame
            XCTAssertLessThan(label.maxY, app.staticTexts["History row \(first)"].frame.minY)
            XCTAssertGreaterThan(label.minY, app.staticTexts["History row \(first - 1)"].frame.maxY)
        }
    }

    func testTheDayFloatsWhileScrollingThenGoes() throws {
        launch(["-demoLongHistory", "14", "-demoNumberedRows", "YES", "-demoDayRest", "6"])
        app.swipeDown(velocity: .slow)
        XCTAssertEqual(probe()["day"], "Today")
        for _ in 0..<12 where probe()["day"] != "Yesterday" { app.swipeDown() }
        XCTAssertEqual(probe()["day"], "Yesterday")
        Thread.sleep(forTimeInterval: 8)
        XCTAssertEqual(probe()["day"], "-", "the day stays over a chat at rest")
    }

    /// Row 75, the first shown, has a label only until the page before it is
    /// loaded. The reader at row 78 must not see anything move.
    func testALabelThatGoesWithAnEarlierPageDoesNotMoveTheReader() throws {
        launch(["-demoLongHistory", "14", "-demoNumberedRows", "YES", "-scrollTo", "78"])
        let end = Date().addingTimeInterval(15)
        while probe()["firstShift"] == nil, Date() < end { Thread.sleep(forTimeInterval: 0.65) }
        let fields = probe()
        let y = try number("beforeY", fields)
        XCTAssertEqual(fields["first"], "15")
        XCTAssertEqual(try number("firstShift", fields), 0, accuracy: 2)
        XCTAssertLessThanOrEqual(try number("drift", fields), 2)
        XCTAssertEqual(try number("afterY", fields), y, accuracy: 2)
        XCTAssertEqual(Double(app.staticTexts["History row 78"].frame.minY), y, accuracy: 2)
        // The label of the page's edge is gone, the real one is above row 60.
        let gap = app.staticTexts["History row 75"].frame.minY - app.staticTexts["History row 74"].frame.maxY
        let marked = app.staticTexts["History row 60"].frame.minY - app.staticTexts["History row 59"].frame.maxY
        XCTAssertGreaterThan(marked, gap + 20)
    }

    /// The day over a chat is that chat's own. The chat chosen in the list
    /// rests at its end, although it is laid out while the list slides away.
    func testAnotherChatHasItsOwnDayAndRestsAtItsEnd() throws {
        launch(["-demoLongHistory", "14", "-demoNumberedRows", "YES", "-demoDayRest", "60"])
        app.swipeDown(); app.swipeDown()
        XCTAssertNotEqual(probe()["day"], "-")
        XCTAssertEqual(probe()["atBottom"], "false")
        try open("Health")
        XCTAssertEqual(app.staticTexts.matching(identifier: "Today").count, 1)
        XCTAssertFalse(app.staticTexts["Yesterday"].exists, "a day of the other chat")
        try open("Bree")
        XCTAssertEqual(try number("y", probe()), try number("maxY", probe()), accuracy: 2)
        XCTAssertTrue(app.staticTexts["History row 134"].isHittable, "the newest message is not on the screen")
    }

    private func open(_ assistant: String) throws {
        app.descendants(matching: .any).matching(identifier: "chat.title").firstMatch.tap()
        let row = app.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", assistant)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "\(assistant) is not in the list")
        row.tap()
        XCTAssertTrue(app.buttons["assistants.close"].waitForNonExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1)
        XCTAssertEqual(probe()["day"], "-", "a day floats over a chat nobody scrolled")
        XCTAssertEqual(probe()["atBottom"], "true")
    }

    /// In the chat itself, without the day over it and with it. Pasting
    /// shows what was copied: the word, not the whole message.
    func testADoubleTapSelectsAWordAndCopiesIt() throws {
        for scrolled in [false, true] {
            launch(["-demoLongHistory", "14", "-demoNumberedRows", "YES", "-demoDayRest", "60"])
            if scrolled { app.swipeDown(velocity: .slow) }
            XCTAssertEqual(probe()["day"], scrolled ? "Today" : "-")
            let composer = app.descendants(matching: .any).matching(identifier: "composer.text").firstMatch
            let rows = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "History row"))
            let row = try XCTUnwrap(rows.allElementsBoundByIndex.last { $0.isHittable && $0.frame.maxY < composer.frame.minY - 20 },
                                    "no message in reach")
            row.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 20, dy: row.frame.height / 2)).doubleTap()
            try tapMenu("Copy")
            XCTAssertEqual(probe()["day"], scrolled ? "Today" : "-")
            composer.tap()
            composer.press(forDuration: 1)
            try tapMenu("Paste")
            XCTAssertEqual(composer.value as? String, "History", "scrolled: \(scrolled)")
            app.terminate()
        }
    }

    private func tapMenu(_ title: String) throws {
        let item = app.menuItems[title], button = app.buttons[title]
        XCTAssertTrue(item.waitForExistence(timeout: 5) || button.exists, "\(title) is not offered")
        (item.exists ? item : button).tap()
        Thread.sleep(forTimeInterval: 0.6)
    }

    func testPictures() throws {
        launch(["-demoLongHistory", "3", "-demoDayRest", "8"])
        app.swipeDown(); app.swipeDown()
        keep("1-days")
        app.swipeDown(velocity: .slow)
        keep("2-days")
        app.terminate()
        XCUIDevice.shared.appearance = .dark
        launch(["-demoLongHistory", "3", "-demoDayRest", "8"], language: "it")
        app.swipeDown(); app.swipeDown(); app.swipeDown()
        keep("3-days-it")
    }
}
