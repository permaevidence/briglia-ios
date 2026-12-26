import XCTest

/// An assistant is deleted from the iPhone, with the system's real question
/// about who is holding it and against the real Briglia CLI
/// (`BRIGLIA_LAB_SCENES=delete tools/lab-scenes.sh`). That question makes the
/// app inactive for a moment, which no replaced question shows.
///
/// 1. Face ID, answered by the simulator.
/// 2. Without Face ID: the passcode, typed.
/// 3. The app comes back while Settings is open and the computer doesn't
///    answer yet: a picture of whose face Settings shows.
/// 4. Face ID doesn't know the face, the question is cancelled and asked
///    again, and then the right face looks at it.
/// 5. A changed name is saved.
///
/// Create and Save are tapped while the keyboard is still open, and one tap
/// has to do.
final class DeleteSceneTests: XCTestCase {
    private var steps: URL!
    private var shots: URL?
    private var step = 0
    private let app = XCUIApplication()
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    func test1FaceID() throws {
        try launch()
        _ = try computer("face-on")
        try create("Work")
        try review("Work")
        _ = try computer("record")
        askForTheFace()
        shot("1-face-question")
        _ = try computer("face-match")
        try confirm("Work", "face")
    }

    func test2Passcode() throws {
        try launch()
        _ = try computer("face-off")
        try create("Garden")
        try review("Garden")
        _ = try computer("record")
        element("manage.verify").tap()
        let field = springboard.secureTextFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 15), "the system does not ask for the passcode")
        shot("2-passcode-question")
        field.tap()
        // A simulator has none and takes any.
        field.typeText("1234\n")
        try confirm("Garden", "passcode")
    }

    func test3SettingsWhileTheListIsReadAgain() throws {
        try launch()
        try create("Studio")
        element("chat.settings").tap()
        XCTAssertTrue(element("settings.assistantName").waitForExistence(timeout: 15), "Settings did not open")
        Thread.sleep(forTimeInterval: 2)
        shot("3-settings-before")
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 40)
        _ = try computer("freeze")
        app.activate()
        Thread.sleep(forTimeInterval: 2)
        shot("3-settings-while-asked")
        XCTAssertTrue(element("settings.assistantName").exists, "Settings closed")
        _ = try computer("thaw")
    }

    func test4FaceIDRefusedOnce() throws {
        try launch()
        _ = try computer("face-on")
        try create("Home")
        try review("Home")
        _ = try computer("record")
        askForTheFace()
        _ = try computer("face-nomatch")
        Thread.sleep(forTimeInterval: 2)
        shot("4-not-recognized")
        print("SCENE refused, the system offers: \(springboard.buttons.allElementsBoundByIndex.map(\.label).filter { !$0.isEmpty }.prefix(8))")
        let cancel = springboard.buttons["Cancel"].firstMatch
        if cancel.waitForExistence(timeout: 10) { cancel.tap() }
        Thread.sleep(forTimeInterval: 2)
        shot("4-after-the-refusal")
        print("SCENE refused, after the system's answer: \(page())")
        XCTAssertTrue(element("manage.verify").exists, "the page closed after a refused face")
        XCTAssertFalse(element("manage.delete").exists, "a refused face confirms the deletion")
        askForTheFace()
        _ = try computer("face-match")
        try confirm("Home", "refused-once")
    }

    func test5SaveWithTheKeyboardOpen() throws {
        try launch()
        element("chat.settings").tap()
        let name = element("settings.assistantName")
        XCTAssertTrue(name.waitForExistence(timeout: 15), "Settings did not open")
        name.tap()
        let field = element("manage.name")
        XCTAssertTrue(field.waitForExistence(timeout: 15), "the page did not open")
        field.tap()
        field.typeText("My ")
        try tapOnce("manage.save")
        let saved = NSPredicate(format: "label CONTAINS 'My'")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "settings.assistantName").matching(saved)
            .firstMatch.waitForExistence(timeout: 60), "the new name is not in Settings")
        shot("5-saved")
        print("SCENE saved with one tap: \(name.label)")
    }

    // MARK: Steps

    /// With the keyboard open, as it is after typing.
    private func tapOnce(_ identifier: String) throws {
        let button = element(identifier)
        for _ in 0..<4 where !(button.exists && button.isHittable) { app.swipeUp() }
        for _ in 0..<30 where !button.isEnabled { Thread.sleep(forTimeInterval: 1) }
        XCTAssertTrue(app.keyboards.firstMatch.exists, "the keyboard is closed, so this tap would show nothing")
        button.tap()
        guard button.waitForNonExistence(timeout: 10) else {
            shot("\(identifier)-first-tap")
            print("SCENE the first tap on \(identifier) did nothing")
            return XCTFail("the first tap on \(identifier) did nothing")
        }
    }

    private func askForTheFace() {
        element("manage.verify").tap()
        // The system asks once whether Briglia may use Face ID.
        for word in ["Allow", "OK"] where springboard.buttons[word].waitForExistence(timeout: 4) {
            springboard.buttons[word].tap()
            break
        }
        Thread.sleep(forTimeInterval: 1.5)
    }

    /// What the page shows after the system's answer, until the button to
    /// delete is ready. Then it is tapped, and the assistant has to go.
    private func confirm(_ name: String, _ way: String) throws {
        print("SCENE \(way), after the system's answer: \(watch(10, way))")
        let button = element("manage.delete")
        guard button.exists, button.isEnabled else {
            print("SCENE \(way): \(try computer("recorded-\(way)")); on the computer: \(try computer("assistants"))")
            return XCTFail("\(way): \(name) can't be deleted")
        }
        button.tap()
        // How it looks when the pages close by themselves is in the video.
        let after = watch(15, "\(way)-deleted")
        let left = try computer("assistants", until: { !$0.contains(name) })
        print("SCENE \(way), after the last button: \(after); \(try computer("recorded-\(way)")); on the computer: \(left)")
        XCTAssertFalse(left.contains(name), "\(way): \(name) is still there")
        XCTAssertTrue(row(name).waitForNonExistence(timeout: 30))
    }

    /// What is on the screen, with a picture and the time of every change.
    private func watch(_ seconds: TimeInterval, _ name: String) -> String {
        let start = Date()
        var seen: [(at: TimeInterval, page: String)] = []
        while Date().timeIntervalSince(start) < seconds {
            let now = page()
            guard seen.last?.page != now else { continue }
            seen.append((Date().timeIntervalSince(start), now))
            shot("\(name)-\(seen.count)")
        }
        return seen.map { String(format: "%.1f s: ", $0.at) + $0.page }.joined(separator: "; ")
    }

    private func page() -> String {
        let button = element("manage.delete")
        if button.exists { return button.isEnabled ? "the button is ready" : "the button is pale" }
        if element("manage.outdated").exists { return "the form, nothing was sent" }
        if element("manage.name").exists { return "the form" }
        if element("manage.verify").exists { return "the question" }
        if element("settings.assistantName").exists { return "Settings" }
        let chat = element("chat.title")
        if chat.exists, chat.isHittable { return "the chat of " + chat.label }
        return app.state == .runningForeground ? "another page" : "the system"
    }

    private func review(_ name: String) throws {
        element("chat.settings").tap()
        XCTAssertTrue(element("settings.assistantName").waitForExistence(timeout: 15), "Settings did not open")
        element("settings.assistantName").tap()
        let button = element("manage.review")
        XCTAssertTrue(button.waitForExistence(timeout: 15), "\(name)'s page did not open")
        if !button.isHittable { app.swipeUp() }
        button.tap()
        XCTAssertTrue(element("manage.verify").waitForExistence(timeout: 10), "there is no question")
        Thread.sleep(forTimeInterval: 1)
    }

    /// A new assistant, and its chat open.
    private func create(_ name: String) throws {
        openList()
        element("assistants.create").tap()
        let field = element("creation.name")
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the form did not open")
        field.tap()
        field.typeText(name)
        try tapOnce("creation.apply")
        // Its chat opens by itself.
        let deadline = Date().addingTimeInterval(180)
        while Date() < deadline, !title.contains(name) { Thread.sleep(forTimeInterval: 0.5) }
        guard title.contains(name) else {
            return XCTFail("\(name)'s chat did not open; on the computer: \(try computer("assistants"))")
        }
        let ready = NSPredicate(format: "label CONTAINS 'Ready'")
        let settled = app.descendants(matching: .any).matching(identifier: "chat.title").matching(ready).firstMatch
        XCTAssertTrue(settled.waitForExistence(timeout: 60), "\(name) is not ready")
        Thread.sleep(forTimeInterval: 5)
        print("SCENE created: \(try computer("assistants"))")
    }

    /// Whose chat it is, and how it is doing.
    private var title: String {
        let title = element("chat.title")
        return title.exists ? title.label : ""
    }

    private func openList() {
        guard !element("assistants.close").exists, !element("creation.name").exists,
              element("chat.title").waitForExistence(timeout: 20), element("chat.title").isHittable else { return }
        element("chat.title").tap()
        _ = element("assistants.create").waitForExistence(timeout: 20)
    }

    private func row(_ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name + ",")).firstMatch
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func shot(_ name: String) {
        guard let shots else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: shots.appendingPathComponent(name + ".png"))
    }

    private func computer(_ word: String, timeout: TimeInterval = 90) throws -> String {
        step += 1
        let answer = steps.appendingPathComponent("\(step).answer")
        try Data(word.utf8).write(to: steps.appendingPathComponent("\(step).request"), options: .atomic)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = try? String(contentsOf: answer, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                XCTAssertFalse(trimmed.hasPrefix("ERROR"), "the computer could not do \"\(word)\": \(trimmed)")
                return trimmed
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTFail("the computer did not answer \"\(word)\"")
        return ""
    }

    private func computer(_ word: String, until condition: (String) -> Bool) throws -> String {
        let deadline = Date().addingTimeInterval(90)
        var last = ""
        while Date() < deadline {
            last = try computer(word)
            if condition(last) { return last }
            Thread.sleep(forTimeInterval: 2)
        }
        return last
    }

    /// Paired by the first scene that runs.
    private func launch() throws {
        guard let folder = ProcessInfo.processInfo.environment["BRIGLIA_LAB_STEPS"] else {
            throw XCTSkip("the laboratory is not running: run this through BRIGLIA_LAB_SCENES=delete tools/lab-scenes.sh")
        }
        steps = URL(fileURLWithPath: folder)
        step = (try? FileManager.default.contentsOfDirectory(atPath: folder))?.filter { $0.hasSuffix(".request") }.count ?? 0
        shots = ProcessInfo.processInfo.environment["BRIGLIA_LAB_SHOTS"].map { URL(fileURLWithPath: $0) }
        continueAfterFailure = false
        app.launchArguments = ["-link", "live", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        LiveLaunch.guarded(app)
        if let control = ProcessInfo.processInfo.environment["BRIGLIA_LAB_LOG_CONTROL"] {
            app.launchArguments += ["-labLogControl", control]
        }
        app.launch()
        guard element("welcome.scan").waitForExistence(timeout: 20) else { return }
        element("welcome.scan").tap()
        let code = try computer("pair")
        XCTAssertTrue(code.hasPrefix("briglia://pair?"), "the computer gave no pairing code")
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
}
