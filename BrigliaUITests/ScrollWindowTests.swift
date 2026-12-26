import XCTest

/// The sample-data tests and the laboratory read the same geometry.
func scrollFields(_ label: String) -> [String: String] {
    var values: [String: String] = [:]
    for part in label.split(separator: ";") {
        let pair = part.split(separator: "=", maxSplits: 1)
        if pair.count == 2 { values[String(pair[0])] = String(pair[1]) }
    }
    return values
}

final class ScrollWindowTests: XCTestCase {
    private let app = XCUIApplication()
    private var arrow: XCUIElement { app.buttons["Jump to latest"] }
    private var earlier: XCUIElement { app.buttons["chat.earlier"] }
    private var composer: XCUIElement { element("composer.text") }
    private var workingBar: XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Reading Quote-Huawei.pdf")).firstMatch
    }
    private var reply: XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "retry the mail archive tonight")).firstMatch
    }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func launch(_ arguments: [String] = [], working: Bool = false) {
        continueAfterFailure = false
        // Fourteen complete conversations plus today's nine rows = 135
        // (134 while working). The long reply is the real demo Markdown.
        app.launchArguments = ["-link", "demo", "-screen", "chat", "-state", working ? "working" : "idle",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-demoLongHistory", "14", "-demoNumberedRows", "YES"] + arguments
        app.launch()
    }

    private func waitFor(message: @autoclosure () -> String = "Timed out waiting for the chat",
                         _ condition: () -> Bool, timeout: TimeInterval = 15) {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return }
            Thread.sleep(forTimeInterval: 0.65)
        }
        XCTFail(message())
    }

    private func sample() -> [String: String] {
        scrollFields(element("chat.scrollProbe").label)
    }

    private func number(_ key: String, _ fields: [String: String]) throws -> Double {
        try XCTUnwrap(fields[key].flatMap(Double.init), "Missing \(key) in \(fields)")
    }

    private func newest(_ line: XCUIElement) {
        waitFor { line.exists }
        Thread.sleep(forTimeInterval: 0.65)
        let frame = line.frame
        XCTAssertGreaterThan(frame.height, 0)
        XCTAssertGreaterThan(frame.minY, element("chat.title").frame.maxY)
        XCTAssertLessThanOrEqual(frame.maxY, composer.frame.minY + 2)
        XCTAssertFalse(arrow.exists)
        XCTAssertEqual(sample()["atBottom"], "true")
    }

    func testAutomaticEarlierKeepsTheSameFrameAndLoadsAgainToStart() throws {
        try checkBothPages(working: false, first: "15")
    }

    /// The dot of the bar above the composer pulses all the while.
    func testAutomaticEarlierWhileWorkingKeepsTheSameFrame() throws {
        try checkBothPages(working: true, first: "14")
    }

    /// Something over the chat is animated all the while.
    func testAutomaticEarlierUnderAnAnimationKeepsTheSameFrame() throws {
        try checkBothPages(working: false, first: "15", extra: ["-demoAnimation", "YES"])
    }

    /// The rows are more than twice as high: one above the reader instead
    /// of three, and more swipes.
    func testAutomaticEarlierWithTheLargestTextKeepsTheSameFrame() throws {
        try checkBothPages(working: false, first: "15", row: 76, swipes: 20, toStart: 8, extra: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
    }

    /// The page arrives under a finger that keeps moving: the rows follow the
    /// finger and nothing else.
    func testAutomaticEarlierUnderASlowFingerFollowsOnlyTheFinger() throws {
        launch(["-scrollTo", "86"])
        waitFor { self.sample()["row"] != nil }
        let before = sample()
        XCTAssertEqual(before["first"], "75", "the page was loaded before the finger came")
        // Not at the edge of the screen: a slow finger doesn't move the chat
        // from there.
        let speed = 40.0
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: 240)),
                   withVelocity: XCUIGestureVelocity(CGFloat(speed)), thenHoldForDuration: 0.5)
        let fields = sample()
        XCTAssertEqual(fields["first"], "15", "no page under the finger. Before \(before), after \(fields)")
        XCTAssertEqual(fields["direct"], "true")
        // Laying out the page takes about a tenth of a second. The first
        // frame after it can be older than the finger's last movement, but
        // the row is never outside the finger's way.
        let first = try number("firstShift", fields)
        XCTAssertGreaterThanOrEqual(first, -2, "\(fields)")
        XCTAssertLessThanOrEqual(first, try speed * number("firstShiftTime", fields) + 2, "\(fields)")
        // A quarter of a second later the row is just where the finger is:
        // what it did meanwhile is not lost.
        XCTAssertEqual(try number("laterShift", fields), try speed * number("laterShiftTime", fields), accuracy: 2, "\(fields)")
        // The rest of the way, and not a page more.
        XCTAssertGreaterThan(try number("drift", fields), 5)
        XCTAssertLessThan(try number("drift", fields), 240)
    }

    /// If the chat's scroll view isn't found, SwiftUI's own scroll loads the
    /// page. The other tests notice it (`direct`).
    func testEarlierWithoutTheScrollViewKeepsAReaderAtRest() throws {
        guard #available(iOS 18.0, *) else { throw XCTSkip("Before iOS 18 there is no other way") }
        launch(["-scrollTo", "78", "-demoNoScrollView", "YES"])
        try checkAutomaticLoad(direct: false)
    }

    private func checkBothPages(working: Bool, first: String, row: Int = 78, swipes: Int = 8, toStart: Int = 3,
                                extra: [String] = []) throws {
        // Land inside the threshold with no residual drag. The window can
        // expand before the first display tick. Wait for that sample.
        // The probe retains the worst drift between XCTest polls.
        launch(["-scrollTo", "\(row)"] + extra, working: working)
        var loaded: [String: String] = [:]
        waitFor(message: "The first page did not load by itself. Last probe \(loaded)") {
            loaded = self.sample()
            return loaded["first"] == first && loaded["firstShift"] != nil
        }
        let id = try XCTUnwrap(loaded["loadedRow"])
        let y = try number("beforeY", loaded)
        XCTAssertEqual(try number("firstShift", loaded), 0, accuracy: 2)
        XCTAssertLessThanOrEqual(try number("drift", loaded), 2)
        for _ in 0..<3 {
            Thread.sleep(forTimeInterval: 0.65)
            let fields = sample()
            XCTAssertEqual(fields["row"], id)
            XCTAssertLessThanOrEqual(try number("drift", fields), 2)
            XCTAssertEqual(try number("afterY", fields), y, accuracy: 2)
            XCTAssertEqual(Double(app.staticTexts["History row \(row)"].frame.minY), y, accuracy: 2)
        }

        // Cross the next threshold under momentum, not via a second route.
        var second = loaded
        for _ in 0..<swipes {
            if second["first"] != "0" { app.swipeDown(velocity: .fast) }
            Thread.sleep(forTimeInterval: 0.65)
            second = sample()
            if second["first"] == "0", second["firstShift"] != nil { break }
        }
        XCTAssertEqual(second["first"], "0")
        XCTAssertNotEqual(second["loadedRow"], id)
        // A moving finger or deceleration can advance the row between
        // frames. It must not leap by the height of the inserted page.
        XCTAssertLessThan(abs(try number("firstShift", second)), try number("container", second))
        XCTAssertEqual(second["direct"], "true", "the chat's scroll view was not found")
        // The swipe goes on after the page has arrived.
        Thread.sleep(forTimeInterval: 0.65)
        XCTAssertGreaterThan(try number("drift", sample()), 100)
        for _ in 0..<toStart {
            if app.staticTexts["History row 0"].isHittable { break }
            app.swipeDown()
            Thread.sleep(forTimeInterval: 0.65)
        }
        XCTAssertEqual(sample()["first"], "0")
        XCTAssertFalse(earlier.exists)
        XCTAssertTrue(app.staticTexts["History row 0"].isHittable)
    }

    private func checkAutomaticLoad(direct: Bool = true) throws {
        waitFor { self.sample()["firstShift"] != nil }
        let fields = sample()
        XCTAssertEqual(fields["direct"], "\(direct)")
        let y = try number("beforeY", fields)
        XCTAssertEqual(fields["first"], "15")
        XCTAssertEqual(fields["row"], try XCTUnwrap(fields["loadedRow"]))
        XCTAssertEqual(try number("firstShift", fields), 0, accuracy: 2)
        XCTAssertLessThanOrEqual(try number("drift", fields), 2)
        XCTAssertEqual(try number("afterY", fields), y, accuracy: 2)
        XCTAssertEqual(Double(app.staticTexts["History row 78"].frame.minY), y, accuracy: 2)
        XCTAssertTrue(arrow.exists)
    }

    func testDelayedPortraitAboveReaderAfterAutomaticLoad() throws {
        launch(["-scrollTo", "78", "-demoDelayedPortrait", "YES"])
        // The probe captures the loading row during the prepend, even if
        // the poster arrives before XCTest gets its first snapshot.
        let video = app.buttons["file.video"]
        waitFor { video.exists && video.label == "Video, 0:07" }
        XCTAssertEqual(video.frame.width, 230, accuracy: 2)
        XCTAssertEqual(video.frame.height, 170, accuracy: 2)
        let fields = sample()
        let loading = try number("loadingPortraitHeight", fields)
        XCTAssertGreaterThan(loading, 170)
        XCTAssertEqual(try number("portraitHeight", fields), loading, accuracy: 0.5)
        try checkAutomaticLoad()
    }

    func testReplyDuringAutomaticMeasurementDoesNotAdvanceReader() throws {
        launch(["-scrollTo", "78", "-demoScrollChange", "reply"])
        try checkAutomaticLoad()
        arrow.tap()
        newest(app.staticTexts["Reply during measurement"])
    }

    private func checkReader(_ before: [String: String]) throws {
        Thread.sleep(forTimeInterval: 0.65)
        let after = sample()
        XCTAssertEqual(after["first"], before["first"])
        XCTAssertEqual(after["row"], try XCTUnwrap(before["row"]))
        XCTAssertEqual(try number("rowY", after), try number("rowY", before), accuracy: 2)
        XCTAssertTrue(arrow.exists)
    }

    func testMirroredUserMessageKeepsReaderAndArrow() throws {
        launch(["-demoScrollChange", "mirror"])
        app.swipeDown()
        waitFor { self.arrow.exists }
        let mirror = app.staticTexts["Message from another phone"]
        XCTAssertFalse(mirror.exists)
        let before = sample()
        waitFor { mirror.exists }
        try checkReader(before)
    }

    func testOtherVaultEraseKeepsReaderAndArrow() throws {
        launch(["-demoScrollChange", "erase"])
        app.swipeDown()
        waitFor { self.arrow.exists }
        let before = sample()
        XCTAssertNil(before["erasedOtherVault"])
        waitFor { self.sample()["erasedOtherVault"] == "true" }
        try checkReader(before)
    }

    func testVoiceOverEarlierButtonLoadsOneStep() {
        // Exercise the same explicit button path used with VoiceOver on.
        launch(["-demoVoiceOver", "YES", "-scrollTo", "75"])
        let probe = element("chat.scrollProbe")
        var last: [String: String] = [:]
        func readProbe() {
            last = probe.exists ? scrollFields(probe.label) : [:]
        }

        waitFor(message: "Route to row 75 did not settle with the arrow visible. Last probe \(last)") {
            let previous = last
            readProbe()
            return last["first"] == "75" && last["atBottom"] == "false" && last["row"] != nil
                && last == previous && self.arrow.exists
        }
        app.swipeDown()
        waitFor(message: "Earlier button did not become hittable after the swipe. Last probe \(last)") {
            readProbe()
            return self.earlier.exists && self.earlier.isHittable
        }
        XCTAssertEqual(earlier.label, "Show earlier messages")
        readProbe()
        XCTAssertEqual(last["first"], "75")
        // The probe has no explicit ready flag. Missing row geometry at
        // the tap is evidence that the layout needed by earlier() was late.
        let atTap = last
        let missingLayout = atTap["row"] == nil || atTap["rowY"] == nil
        var retried = false
        earlier.tap()
        waitFor(message: "Earlier did not expand to row 15. At tap \(atTap), missing layout \(missingLayout), retried \(retried). Last probe \(last)") {
            readProbe()
            if last["first"] == "15" { return true }
            if missingLayout, !retried, last["first"] == "75", last["loadedRow"] == nil,
               last["row"] != nil, last["rowY"] != nil, self.earlier.isHittable {
                retried = true
                self.earlier.tap()
            }
            return false
        }
    }

    func testScrollUpAndJumpToLatest() {
        launch()
        XCTAssertEqual(sample()["first"], "75")
        app.swipeDown()
        waitFor { self.arrow.exists }
        arrow.tap()
        newest(app.staticTexts["History row 134"])
    }

    func testOwnSendWhileReadingRePins() {
        launch()
        app.swipeDown()
        waitFor { self.arrow.exists }
        composer.tap()
        composer.typeText("Back to the newest message")
        XCTAssertTrue(arrow.exists)
        app.buttons["Send"].tap()
        newest(app.staticTexts["Back to the newest message"])
    }

    func testReplyWhileReadingKeepsTopMessageAndArrow() throws {
        launch(["-demoReplyAfter", "8"], working: true)
        app.swipeDown()
        waitFor { self.arrow.exists }
        let before = sample()
        let row = try XCTUnwrap(before["row"])
        XCTAssertTrue(workingBar.exists)
        waitFor { self.reply.exists }
        Thread.sleep(forTimeInterval: 0.65)
        let after = sample()
        XCTAssertEqual(after["row"], row)
        XCTAssertEqual(try number("rowY", before), try number("rowY", after), accuracy: 2)
        XCTAssertTrue(arrow.exists)
        arrow.tap()
        newest(reply)
    }

    func testReplyAtBottomAsWorkingBarCloses() {
        launch(["-demoReplyAfter", "4"], working: true)
        XCTAssertTrue(workingBar.exists)
        newest(reply)
        XCTAssertFalse(workingBar.exists)
    }

    func testReplyAtBottomWithKeyboard() {
        launch(["-demoReplyAfter", "6"], working: true)
        composer.tap()
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        XCTAssertTrue(workingBar.exists)
        newest(reply)
        XCTAssertTrue(app.keyboards.firstMatch.exists)
    }

    func testReplacementWhileReadingStartsAtNewTail() {
        launch(["-demoWipeAfter", "6"])
        app.swipeDown()
        waitFor { self.arrow.exists }
        newest(app.staticTexts["Replacement row 91"])
        XCTAssertEqual(sample()["first"], "32")
        XCTAssertFalse(app.staticTexts["History row 134"].exists)
    }

    func testReplyBehindThenActivate() {
        launch(["-demoReplyAfter", "5"], working: true)
        XCTAssertTrue(workingBar.exists)
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 7)
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
        newest(reply)
    }
}
