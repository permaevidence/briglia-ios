import XCTest

/// (Build 6, the owner's report of 2026-12-13) where the chat rests when a
/// long reply lands, against the real Briglia CLI in the private laboratory
/// (`BRIGLIA_LAB_SCENES=scroll tools/lab-scenes.sh`). The fake model answers
/// a text holding `LABLONG<seconds>-<tag>` after that many seconds with a long
/// Markdown reply ending in `LAB-END-<tag>`.
///
/// The owner saw, after a reply, a chat showing only empty space below the
/// last message with "Jump to latest" up: while waiting in the app, and when
/// he opened the app from the "New message" notification. Every path is
/// looked at for some seconds after the reply lands: the scroll view must
/// never rest below its content (the DEBUG probe `chat.scrollProbe`), and a
/// chat that was at the bottom must stay at the newest message.
final class ScrollSceneTests: XCTestCase {
    private var steps: URL!
    private var shots: URL?
    private var step = 0
    private let app = XCUIApplication()
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    private func computer(_ word: String, timeout: TimeInterval = 90) throws -> String {
        step += 1
        let request = steps.appendingPathComponent("\(step).request")
        let answer = steps.appendingPathComponent("\(step).answer")
        try Data(word.utf8).write(to: request, options: .atomic)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = try? Data(contentsOf: answer), let text = String(data: data, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                XCTAssertFalse(trimmed.contains("ERROR"), "the computer could not do \"\(word)\": \(trimmed)")
                return trimmed
            }
            Thread.sleep(forTimeInterval: 1)
        }
        XCTFail("the computer did not answer \"\(word)\"")
        return ""
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func shot(_ name: String) {
        guard let shots else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: shots.appendingPathComponent(name + ".png"))
    }

    private func scene(_ text: String) { print("SCENE \(text)") }

    private func launch() throws {
        guard let folder = ProcessInfo.processInfo.environment["BRIGLIA_LAB_STEPS"] else {
            throw XCTSkip("the laboratory is not running: run this through BRIGLIA_LAB_SCENES=scroll tools/lab-scenes.sh")
        }
        steps = URL(fileURLWithPath: folder)
        step = (try? FileManager.default.contentsOfDirectory(atPath: folder))?.filter { $0.hasSuffix(".request") }.count ?? 0
        shots = ProcessInfo.processInfo.environment["BRIGLIA_LAB_SHOTS"].map { URL(fileURLWithPath: $0) }
        continueAfterFailure = true
        app.launchArguments = ["-link", "live", "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-labAskAlerts", "YES"]
        LiveLaunch.guarded(app)
        if let control = ProcessInfo.processInfo.environment["BRIGLIA_LAB_LOG_CONTROL"] {
            app.launchArguments += ["-labLogControl", control]
        }
        app.launch()
    }

    private func pair() throws {
        XCTAssertTrue(element("welcome.scan").waitForExistence(timeout: 60), "no welcome screen")
        element("welcome.scan").tap()
        let code = try computer("pair")
        XCTAssertTrue(code.hasPrefix("briglia://pair?"), "the computer gave no pairing code: \(code)")
        let field = element("pairing.code")
        XCTAssertTrue(field.waitForExistence(timeout: 30))
        field.tap()
        field.typeText(code)
        element("pairing.connect").tap()
        XCTAssertTrue(element("paired.start").waitForExistence(timeout: 90), "the phone was not paired")
        element("paired.start").tap()
        // The question about alerts (asked when the chat is first shown).
        let allow = springboard.buttons["Allow"]
        if allow.waitForExistence(timeout: 10) { allow.tap() }
    }

    /// How far the scroll view rests below its content (positive: empty
    /// space below the last message), and the probe's line.
    private func over() -> (Double, String) {
        let label = element("chat.scrollProbe").label
        let fields = scrollFields(label)
        guard let y = fields["y"].flatMap(Double.init), let content = fields["content"].flatMap(Double.init),
              let container = fields["container"].flatMap(Double.init), let top = fields["top"].flatMap(Double.init) else {
            XCTFail("Missing scroll geometry in \(label)")
            return (0, label)
        }
        return (y - (content - container - top), label)
    }

    /// Watches for `seconds`; returns the worst overshoot, and whether
    /// "Jump to latest" was up at the end.
    private func watch(_ seconds: Double, _ tag: String) -> (worst: Double, jumpAtEnd: Bool) {
        var worst = -Double.infinity
        let end = Date().addingTimeInterval(seconds)
        var n = 0
        while Date() < end {
            let (o, label) = over()
            worst = max(worst, o)
            print("PROBE \(tag)#\(n) over=\(String(format: "%.1f", o)) \(label)")
            n += 1
            Thread.sleep(forTimeInterval: 1.0)
        }
        return (worst, app.buttons["Jump to latest"].exists)
    }

    private func send(_ text: String) {
        let composer = element("composer.text")
        XCTAssertTrue(composer.waitForExistence(timeout: 30))
        composer.tap()
        composer.typeText(text)
        app.buttons["Send"].tap()
    }

    private func waitForReply(_ tag: String, timeout: TimeInterval = 60) -> Bool {
        let end = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "LAB-END-" + tag)).firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if end.exists { return true }
            Thread.sleep(forTimeInterval: 1)
        }
        return false
    }

    /// Whether the last line of the reply `tag` is on the screen, between
    /// the header and the composer.
    private func newestShown(_ tag: String) -> (Bool, String) {
        let end = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "LAB-END-" + tag)).firstMatch
        let composer = element("composer.text")
        guard end.exists else { return (false, "not in the tree") }
        let f = end.frame
        let bottom = composer.exists ? composer.frame.minY : app.frame.maxY
        let shown = f.minY >= element("chat.title").frame.maxY && f.maxY <= bottom + 2 && f.height > 0
        return (shown, "frame \(Int(f.minY))..\(Int(f.maxY)) composer at \(Int(bottom))")
    }

    private var blanks = 0
    private var looked = 0

    private func check(_ tag: String, _ result: (worst: Double, jumpAtEnd: Bool)) {
        shot("scroll-\(tag)")
        let (shown, where_) = newestShown(tag)
        looked += 1
        if !shown { blanks += 1; shot("scroll-\(tag)-BLANK") }
        scene("\(tag): newest shown \(shown) (\(where_)), worst overshoot \(String(format: "%.1f", result.worst)) pt, jump at end \(result.jumpAtEnd)")
        XCTAssertTrue(shown, "\(tag): the newest message is not on the screen")
        XCTAssertLessThan(result.worst, 2, "\(tag): the chat rested below its content")
        XCTAssertFalse(result.jumpAtEnd, "\(tag): a chat at the bottom did not stay at the newest message")
    }

    func test1WhereTheChatRests() throws {
        try launch()
        try pair()

        // History: several screens of replies.
        for n in 1...3 {
            send("History \(n) LABLONG1-h\(n)")
            XCTAssertTrue(waitForReply("h\(n)"), "history reply \(n) did not arrive")
        }
        Thread.sleep(forTimeInterval: 2)
        _ = watch(1.5, "history")

        let rounds = Int(ProcessInfo.processInfo.environment["BRIGLIA_SCROLL_ROUNDS"] ?? "") ?? 3
        for round in 1...max(1, rounds) {
            // 1. In front, waiting for the reply.
            send("Stay LABLONG6-stay\(round)")
            _ = watch(3, "stay\(round)-working")
            check("stay\(round)", watch(9, "stay\(round)"))

            // 2. Behind while the computer works, back after the reply landed.
            send("Home LABLONG6-home\(round)")
            Thread.sleep(forTimeInterval: 1.5)
            XCUIDevice.shared.press(.home)
            Thread.sleep(forTimeInterval: 11)
            app.activate()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
            check("home\(round)", watch(6, "home\(round)"))

            // 3. Behind; the "New message" notification opens the app.
            send("Push LABLONG6-push\(round)")
            Thread.sleep(forTimeInterval: 1.5)
            XCUIDevice.shared.press(.home)
            Thread.sleep(forTimeInterval: 10)
            XCTAssertTrue(try computer("push").contains("pushed"))
            let banner = springboard.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS[c] %@", "Briglia")).firstMatch
            if banner.waitForExistence(timeout: 15) {
                banner.tap()
            } else {
                XCTFail("the notification was not shown")
                app.activate()
            }
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20), "the notification did not open the app")
            check("push\(round)", watch(6, "push\(round)"))

            // 4. The keyboard stays up while the reply lands.
            send("Keys LABLONG6-keys\(round)")
            _ = watch(3, "keys\(round)-working")
            check("keys\(round)", watch(9, "keys\(round)"))
        }
        scene("BLANK \(blanks) of \(looked)")

        // Send first (it deliberately re-pins), then read about two
        // screens up while the computer is still working. Hold each drag
        // at its destination so momentum has stopped before sampling.
        send("Read LABLONG25-read")
        Thread.sleep(forTimeInterval: 1)
        for _ in 0..<3 {
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.47, dy: 0.24))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.47, dy: 0.77))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .fast, thenHoldForDuration: 0.4)
        }
        Thread.sleep(forTimeInterval: 1)
        let jump = app.buttons["Jump to latest"]
        XCTAssertTrue(jump.exists, "read: did not get away from the bottom")
        let before = try readingPoint()
        XCTAssertFalse(app.staticTexts["LAB-END-read"].exists, "read: the reply arrived before the measurement")
        XCTAssertTrue(waitForReply("read"), "read: the reply never landed")
        let read = watch(3, "read")
        let after = try readingPoint()
        shot("scroll-read-before-jump")
        scene("read: top \(before.id) at \(before.y), then \(after.id) at \(after.y)")
        XCTAssertEqual(before.id, after.id, "read: a different message is at the top")
        XCTAssertEqual(before.y, after.y, accuracy: 2, "read: moved within the message")
        XCTAssertTrue(read.jumpAtEnd, "read: the arrow disappeared")
        XCTAssertLessThan(read.worst, 2, "read: the chat rested below its content")
        jump.tap()
        Thread.sleep(forTimeInterval: 1)
        check("read", watch(3, "read-latest"))
    }

    private func readingPoint() throws -> (id: String, y: Double) {
        let fields = scrollFields(element("chat.scrollProbe").label)
        return (try XCTUnwrap(fields["row"]), try XCTUnwrap(fields["rowY"].flatMap(Double.init)))
    }
}
