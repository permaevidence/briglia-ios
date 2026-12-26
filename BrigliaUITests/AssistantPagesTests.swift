import XCTest

/// Every page about assistants and computers, opened as a user would, with
/// sample computers (`SampleComputers`: no computer, no relay, no network).
///
/// One test per look. With BRIGLIA_SHOTS set (TEST_RUNNER_BRIGLIA_SHOTS), it
/// writes a picture of each page there: `<number>-<page>-<look>.png`. For the
/// smallest screen, run `testItalianLight` in that simulator.
final class AssistantPagesTests: XCTestCase {
    private var app: XCUIApplication!
    private var look = ""
    private var language = "en"
    private var large = false
    private var shots: URL? { ProcessInfo.processInfo.environment["BRIGLIA_SHOTS"].map { URL(fileURLWithPath: $0) } }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
        super.tearDown()
    }

    func testEnglishLight() { walk("en", dark: false) }
    func testEnglishDark() { walk("en", dark: true) }
    func testItalianLight() { walk("it", dark: false) }
    func testItalianDark() { walk("it", dark: true) }
    func testLargeText() { walk("it", dark: false, large: true) }

    private func walk(_ language: String, dark: Bool, large: Bool = false) {
        self.language = language
        self.large = large
        look = language + (dark ? "-dark" : "") + (large ? "-large" : "")
        XCUIDevice.shared.appearance = dark ? .dark : .light

        list()
        creation()
        editing()
        ai()
        settings()
        update()
        longest()
    }

    // MARK: The pages

    /// The list of assistants beside the chat.
    private func list() {
        open("several")
        need("chat.ai", "the AI line under the message field")
        shot("01-chat")
        for (number, sample) in [("02", "one"), ("03", "several"), ("04", "two"), ("05", "eight"), ("06", "halted"), ("07", "away"),
                                 ("08", "ended"), ("09", "kept"), ("10", "loading"), ("11", "old"), ("12", "oldapp"), ("13", "busy"),
                                 ("18", "expelled")] {
            open(sample)
            drawer()
            shot(number + "-list-" + sample)
        }
        open("halted")
        drawer()
        row("Work").tap()
        gone("assistants.close")
        shot("14-chat-off")
        open("halted")
        drawer()
        row("Garden").tap()
        gone("assistants.close")
        shot("17-chat-failed")
        open("away")
        need("chat.title", "the chat")
        XCTAssertFalse(element("chat.ai").exists, "\(look): an AI line that leads nowhere")
        shot("15-chat-away")
        open("ended")
        need("chat.title", "the chat")
        shot("16-chat-ended")
    }

    private func creation() {
        open("several")
        drawer()
        need("assistants.create", "New assistant").tap()
        let name = need("creation.name", "the name")
        shot("20-new")
        // The suggested name goes with the first letter, wherever the tap was.
        name.tap()
        name.typeText("Work")
        XCTAssertEqual(name.value as? String, "Work", "\(look): the suggested name stayed")
        shot("21-new-name-taken")
        open("several")
        drawer()
        need("assistants.create", "New assistant").tap()
        reach("creation.chooseAI").tap()
        need("ai.effort", "the AI of the new assistant")
        shot("23-new-other-ai")
        open("settling")
        drawer()
        need("assistants.create", "New assistant").tap()
        need("creation.name", "the name, before the AI settings arrived")
        shot("22-new-loading")
        open("hung")
        drawer()
        need("assistants.create", "New assistant").tap()
        reach("creation.apply").tap()
        saysRestart()
        shot("24-new-busy")
    }

    private func editing() {
        open("several", screen: "settings")
        need("settings.assistantName", "the assistant's row").tap()
        need("manage.name", "the first assistant's page")
        shot("30-edit-first")
        open("halted")
        drawer()
        need("assistants.edit", "Edit in the list").tap()
        need("manage.name", "the page of one without a chat")
        need("manage.notStarted", "what helps when one didn't start")
        shot("31-edit-extra")
        reach("manage.review").tap()
        need("manage.verify", "the question")
        shot("32-delete-question")
        reach("manage.verify").tap()
        Thread.sleep(forTimeInterval: 2)
        shot("33-delete-check")
        open("hung", screen: "settings")
        need("settings.assistantName", "the assistant's row").tap()
        reach("manage.mango").tap()
        reach("manage.save").tap()
        saysRestart()
        shot("34-edit-busy")
    }

    private func ai() {
        open("several")
        need("chat.ai", "the AI line").tap()
        need("ai.effort", "the effort")
        shot("40-ai")
        need("ai.effort", "the effort").tap()
        shot("41-ai-effort")
        open("several")
        drawer()
        row("Work").tap()
        gone("assistants.close")
        need("chat.ai", "the AI line of Work").tap()
        need("ai.effort", "the effort").tap()
        let high = app.buttons[language == "it" ? "Alto" : "High"].firstMatch
        if high.waitForExistence(timeout: 5) { high.tap() } else { XCTFail("no High in the effort's menu") }
        reach("ai.apply").tap()
        Thread.sleep(forTimeInterval: 2)
        shot("42-ai-waiting")
        app.buttons[language == "it" ? "Fine" : "Done"].firstMatch.tap()
        gone("ai.accounts")
        shot("43-chat-ai-waiting")
    }

    private func settings() {
        for (number, sample) in [("50", "one"), ("51", "several"), ("52", "away"), ("53", "ended")] {
            open(sample, screen: "settings")
            need("settings.assistantName", "Settings")
            shot(number + "-settings-" + sample)
        }
        // The chat names the button that is really there, word for word.
        for (sample, button) in [("ended", "connection.forget"), ("expelled", "settings.disconnect")] {
            open(sample, screen: "settings")
            need("settings.assistantName", "Settings")
            if sample == "ended" { reach("settings.row.assistants").tap() } else { shot("64-settings-expelled") }
            let label = reach(button).label
            open(sample)
            let sentence = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "“" + label + "”")).firstMatch
            XCTAssertTrue(sentence.waitForExistence(timeout: 10), "\(look): the chat doesn't say: \(label)")
        }
        open("several", screen: "settings")
        reach("settings.disconnect")
        shot("54-settings-bottom")
        element("settings.disconnect").tap()
        reach("settings.disconnect.erase")
        shot("55-remove")
        element("settings.disconnect.erase").tap()
        reach("settings.disconnect.confirmErase")
        shot("56-remove-erase")
        open("away", screen: "settings")
        reach("settings.disconnect").tap()
        reach("settings.disconnect.erase")
        shot("62-remove-away")
        for (number, sample) in [("57", "several"), ("58", "halted"), ("59", "two")] {
            open(sample, screen: "settings")
            reach("settings.row.assistants").tap()
            gone("settings.row.assistants")
            shot(number + "-assistants-" + sample)
            reach("assistants.pair")
        }
        open("several", screen: "settings", ["-page", "accounts"])
        need("settings.reach", "whom a change affects")
        shot("65-accounts-first")
        open("several", screen: "settings", ["-page", "updates"])
        need("settings.reach", "whom a change affects")
        shot("66-updates")
        open("several", screen: "settings", ["-page", "about"])
        need("about.licences", "Licences").tap()
        gone("about.licences")
        shot("67-licences")
    }

    private func update() {
        open("update", ["-demoUpdate", "waiting"])
        need("chat.update.banner", "the update card")
        shot("60-update-waiting")
        open("update", ["-demoUpdate", "accepted"])
        need("chat.update.banner", "the update card")
        shot("63-update-ready")
        open("update", ["-demoUpdate", "offer-managed"])
        need("chat.update.banner", "the update card")
        shot("61-update-offer")
    }

    /// The longest name there can be.
    private func longest() {
        let long = "Contabilità e documenti di tutta la casa"
        open("longest")
        drawer()
        shot("70-long-list")
        row(long).tap()
        gone("assistants.close")
        shot("71-long-chat")
        need("chat.settings", "Settings").tap()
        need("settings.assistantName", "the assistant's row")
        shot("72-long-settings")
        element("settings.assistantName").tap()
        need("manage.name", "its page")
        shot("73-long-edit")
        reach("manage.review").tap()
        need("manage.verify", "the question")
        shot("74-long-delete")
        open("several")
        drawer()
        need("assistants.create", "New assistant").tap()
        let name = need("creation.name", "the name")
        name.tap()
        name.typeText(long)
        shot("75-long-new")
        open("longest")
        drawer()
        row(long).tap()
        gone("assistants.close")
        need("chat.settings", "Settings").tap()
        reach("settings.row.accounts").tap()
        need("settings.reach", "whom a change affects")
        shot("76-long-accounts")
        open("longest", ["-demoUpdate", "waiting"])
        need("chat.update.banner", "the update card")
        shot("77-long-update")
    }

    // MARK: Steps

    private func open(_ sample: String, screen: String = "chat", _ arguments: [String] = []) {
        app = XCUIApplication()
        app.launchArguments = ["-link", "demo", "-computers", sample, "-screen", screen] + arguments
            + (large ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"] : [])
            + ["-AppleLanguages", "(\(language))", "-AppleLocale", language == "it" ? "it_IT" : "en_US"]
        app.launch()
    }

    private func drawer() {
        need("chat.title", "the chat's title").tap()
        need("assistants.close", "the list of assistants")
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// With large text the number of unread messages stands above the name, and
    /// so before it in the label.
    private func row(_ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ OR label CONTAINS %@", name + ",", ", " + name + ",")).firstMatch
    }

    @discardableResult
    private func need(_ identifier: String, _ what: String) -> XCUIElement {
        let item = element(identifier)
        XCTAssertTrue(item.waitForExistence(timeout: 15), "\(look): not found: \(what)")
        return item
    }

    /// Scrolled to if it is below the screen. A swipe can carry it on until it
    /// lies under the title bar, where a tap meets the bar: then back a little.
    @discardableResult
    private func reach(_ identifier: String) -> XCUIElement {
        let item = element(identifier)
        _ = item.waitForExistence(timeout: 3)
        for _ in 0..<8 where !(item.exists && item.isHittable) { app.swipeUp() }
        let bar = app.navigationBars.firstMatch
        if item.exists, bar.exists, item.frame.midY < bar.frame.maxY {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)),
                       withVelocity: .default, thenHoldForDuration: 0.3)
        }
        XCTAssertTrue(item.exists && item.isHittable, "\(look): can't be reached: \(identifier)")
        return item
    }

    /// The way out when a computer refuses every change for good.
    private func saysRestart() {
        let words = language == "it" ? "riavvia il computer" : "restart the computer"
        let text = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 10), "\(look): doesn't say: \(words)")
    }

    private func gone(_ identifier: String) {
        XCTAssertTrue(element(identifier).waitForNonExistence(timeout: 10), "\(look): still there: \(identifier)")
    }

    private func shot(_ name: String) {
        Thread.sleep(forTimeInterval: 0.8)
        guard let shots else { return }
        do {
            try XCUIScreen.main.screenshot().pngRepresentation.write(to: shots.appendingPathComponent("\(name)-\(look).png"))
        } catch {
            XCTFail("a picture could not be written")
        }
    }
}
