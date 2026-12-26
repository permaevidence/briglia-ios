import XCTest

/// The settings layout (2026-11-30, the owner's request), with the sample
/// data only (no peer, no relay, no network): run through
/// tools/settings-scene.sh.
///
/// - the top level is Status, Provider, Assistants, Advanced and About, and
///   nothing else;
/// - every page that left the top level (Web, Helpers, Voice notes, Context,
///   Spending, Notifications, Connection) opens from Advanced, and goes back
///   there;
/// - "Memory" is called "Context" (English) and "Contesto" (Italian), on
///   Settings and on Status;
/// - Assistants offers "Connect a computer" and "Forget … on this
///   phone", whose question still has its Cancel and changes nothing when
///   cancelled; Connection no longer has it;
/// - the Provider page's model and thinking effort are compact menus, and a
///   choice in each is taken; "Another model…" is in the model's menu.
///
/// - with several assistants the same rows stand on the top level, grouped by
///   whose they are (this assistant, this computer, this iPhone), and a page
///   of the computer's settings says how many assistants a change affects.
///
/// With BRIGLIA_SHOTS set (TEST_RUNNER_BRIGLIA_SHOTS), it also takes the
/// screenshots of the layout, menus open included.
final class SettingsLayoutTests: XCTestCase {
    private var app: XCUIApplication!
    private var shots: URL? { ProcessInfo.processInfo.environment["BRIGLIA_SHOTS"].map { URL(fileURLWithPath: $0) } }
    private var look: String { ProcessInfo.processInfo.environment["BRIGLIA_SHOTS_LOOK"] ?? "light" }

    private static let movedPages = ["web", "helpers", "voice", "memory", "spending", "notifications", "connection"]
    private static let topPages = ["status", "model", "assistants", "advanced", "about"]

    private func launch(_ arguments: [String], language: String = "en", assistants: Int = 1) {
        app = XCUIApplication()
        app.launchArguments = ["-link", "demo", "-state", "idle", "-demoAssistants", "\(assistants)"] + arguments
            + ["-AppleLanguages", "(\(language))", "-AppleLocale", language == "it" ? "it_IT" : "en_US"]
        app.launch()
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    @discardableResult
    private func need(_ item: XCUIElement, _ what: String, timeout: TimeInterval = 15) -> XCUIElement {
        XCTAssertTrue(item.waitForExistence(timeout: timeout), "not found: \(what)")
        return item
    }

    private func shot(_ name: String) {
        guard let shots else { return }
        Thread.sleep(forTimeInterval: 0.6)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: shots.appendingPathComponent("\(name)-\(look).png"))
    }

    private func back() { app.navigationBars.buttons.element(boundBy: 0).tap() }

    /// The row of a page, scrolled to if it is below the screen.
    @discardableResult
    private func row(_ page: String) -> XCUIElement {
        let row = element("settings.row." + page)
        for _ in 0..<4 where !(row.exists && row.isHittable) { app.swipeUp() }
        return need(row, "the \(page) row")
    }

    func test1TopLevelIsShortAndEveryMovedPageOpensFromAdvanced() {
        launch(["-screen", "settings"])
        need(app.navigationBars["Settings"], "Settings")
        for page in Self.topPages { need(element("settings.row." + page), "the \(page) row on the top level") }
        need(app.staticTexts["Provider"].firstMatch, "the word Provider on the top level")
        for page in Self.movedPages {
            XCTAssertFalse(element("settings.row." + page).exists, "\(page) is still on the top level")
        }
        XCTAssertFalse(app.staticTexts["Memory"].exists, "\"Memory\" is still shown")
        shot("s01-en-top-level")

        row("advanced").tap()
        need(app.navigationBars["Advanced"], "Advanced")
        shot("s02-en-advanced")
        let titles = ["web": "Web", "helpers": "Helpers", "voice": "Voice notes", "memory": "Context",
                      "spending": "Spending", "notifications": "Notifications", "connection": "Connection"]
        for page in Self.movedPages {
            row(page).tap()
            need(app.navigationBars[titles[page]!], "the \(page) page, titled \(titles[page]!)")
            XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "assistants on")).firstMatch.exists,
                           "\(page) speaks of other assistants when there is one")
            if page == "memory" {
                need(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "% used")).firstMatch, "the context's share in use")
                XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "% full")).firstMatch.exists, "\"% full\" is still shown")
                need(app.buttons["Tidy up now"].firstMatch, "Tidy up now")
                shot("s03-en-context")
            }
            if page == "connection" {
                XCTAssertFalse(element("connection.forget").exists, "Connection still offers Forget")
                XCTAssertFalse(element("connection.delete").exists, "Connection still offers Delete this chat")
                shot("s04-en-connection")
            }
            back()
            need(app.navigationBars["Advanced"], "back from \(page) to Advanced")
        }
        // What Advanced had before the layout is still there.
        need(app.staticTexts["Wait for archiving before replying"].firstMatch, "Advanced's own switches")
        back()
        need(element("settings.row.advanced"), "back to the top level")
    }

    func test2AMovedPageOpenedDirectlyGoesBackToAdvanced() {
        launch(["-screen", "settings", "-page", "memory"])
        need(app.navigationBars["Context"], "the Context page")
        back()
        need(app.navigationBars["Advanced"], "Advanced, under the Context page")
    }

    func test3AssistantsManagesThePairingAndForgetStillAsks() {
        launch(["-screen", "settings"])
        row("assistants").tap()
        need(app.navigationBars["Assistants"], "Assistants")
        need(app.buttons["Connect a computer"], "Connect a computer")
        let forget = need(element("connection.forget"), "Forget on Assistants")
        shot("s05-en-assistants")
        forget.tap()
        need(app.buttons["Forget"], "the question")
        let cancel = need(app.buttons["Cancel"], "the question's Cancel")
        shot("s06-en-forget-question")
        cancel.tap()
        XCTAssertFalse(app.buttons["Forget"].waitForExistence(timeout: 2), "the question stayed open")
        XCTAssertTrue(forget.exists, "Cancel forgot the assistant")
        XCTAssertFalse(app.staticTexts["No longer connected"].exists, "Cancel forgot the assistant")
    }

    func test4ProviderHasCompactMenusAndTheirChoicesAreTaken() {
        launch(["-screen", "settings", "-page", "model"])
        need(app.navigationBars["Provider"], "the Provider page")
        need(element("providers.add"), "Add a provider")
        let model = need(element("provider.model"), "the model's menu")
        let effort = need(element("provider.effort"), "the effort's menu")
        shot("s07-en-provider")
        let before = model.value as? String ?? ""
        model.tap()
        need(app.buttons["Another model…"], "Another model… in the model's menu")
        shot("s08-en-provider-model-menu")
        // Another model of the sample data's list (DeepSeek V4.1 Flash is in
        // use), by its name.
        XCTAssertTrue(before.hasPrefix("DeepSeek V4.1 Flash"), "the sample data's model in use is not DeepSeek V4.1 Flash: \(before)")
        need(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "GPT-6 Sol")).firstMatch, "GPT-6 Sol in the model's menu").tap()
        let changed = expectation(for: NSPredicate(format: "value == %@", "GPT-6 Sol"), evaluatedWith: model)
        XCTAssertEqual(XCTWaiter().wait(for: [changed], timeout: 10), .completed, "the model chosen in the menu was not taken: \(model.value ?? "")")

        effort.tap()
        shot("s09-en-provider-effort-menu")
        let target = (effort.value as? String) == "High" ? "Low" : "High"
        need(app.buttons[target], "\(target) in the effort's menu").tap()
        let taken = expectation(for: NSPredicate(format: "value == %@", target), evaluatedWith: effort)
        XCTAssertEqual(XCTWaiter().wait(for: [taken], timeout: 10), .completed, "the effort chosen in the menu was not taken")

        model.tap()
        need(app.buttons["Another model…"], "Another model…").tap()
        need(app.navigationBars["Another model"], "the Another model page")
    }

    func test5ItalianWordsAndStatus() {
        launch(["-screen", "settings"], language: "it")
        need(app.navigationBars["Impostazioni"], "Impostazioni")
        need(app.staticTexts["Fornitore"].firstMatch, "Fornitore")
        XCTAssertFalse(app.staticTexts["Memoria"].exists, "\"Memoria\" is still shown")
        shot("s11-it-top-level")
        row("advanced").tap()
        need(app.navigationBars["Avanzate"], "Avanzate")
        need(app.staticTexts["Contesto"].firstMatch, "Contesto on Avanzate")
        shot("s12-it-advanced")
        row("memory").tap()
        need(app.navigationBars["Contesto"], "the Contesto page")
        need(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "% in uso")).firstMatch, "the share in use, in Italian")
        shot("s13-it-context")
        back(); back()
        row("assistants").tap()
        need(app.navigationBars["Assistenti"], "Assistenti")
        need(app.buttons["Collega un computer"], "Collega un computer")
        let forget = need(element("connection.forget"), "Dimentica on Assistenti")
        shot("s14-it-assistants")
        forget.tap()
        need(app.buttons["Annulla"], "Annulla").tap()
        XCTAssertTrue(forget.exists, "Annulla forgot the assistant")
        back()
        row("model").tap()
        need(app.navigationBars["Fornitore"], "the Fornitore page")
        shot("s15-it-provider")
        element("provider.model").tap()
        need(app.buttons["Un altro modello…"], "Un altro modello…")
        shot("s16-it-provider-model-menu")
        app.tap() // closes the menu
    }

    func test6StatusSaysContextAndProvider() {
        launch(["-screen", "status"])
        need(app.staticTexts["Context"].firstMatch, "Context on Status")
        need(app.staticTexts["Provider"].firstMatch, "Provider on Status")
        XCTAssertFalse(app.staticTexts["Memory"].exists, "\"Memory\" is still shown on Status")
        shot("s17-en-status")
        element("status.link.memory").tap()
        need(app.navigationBars["Context"], "the Context page from Status")
        back()
        need(app.navigationBars["Advanced"], "Advanced, under the Context page opened from Status")
    }

    /// A header, whatever letters the list shows it in.
    private func header(_ words: String) {
        need(app.staticTexts.matching(NSPredicate(format: "label ==[c] %@", words)).firstMatch, "the group \(words)")
    }

    func test7FourAssistantsGroupSettingsByWhoseTheyAre() {
        launch(["-screen", "settings"], assistants: 4)
        need(app.navigationBars["Settings"], "Settings")
        need(element("settings.assistantName"), "the assistant's card")
        header("This assistant")
        for page in ["status", "model", "memory", "spending", "helpers"] { row(page) }
        shot("s18-en-four-top")
        for page in ["accounts", "web", "voice", "updates", "connection", "notifications"] { row(page) }
        header("This iPhone")
        shot("s19-en-four-bottom")
        row("advanced").tap()
        need(app.staticTexts["Wait for archiving before replying"].firstMatch, "Advanced's own switches")
        for page in Self.movedPages { XCTAssertFalse(element("settings.row." + page).exists, "\(page) is in two places") }

        let shared = "Changes here also apply to the other assistants on Mac mini, except those with their own setting."
        for (page, title) in [("web", "Web"), ("voice", "Voice notes"), ("updates", "Updates"), ("accounts", "Accounts and keys")] {
            launch(["-screen", "settings", "-page", page], assistants: 4)
            need(app.navigationBars[title], "the \(page) page")
            // The computer has its update notices only once.
            need(app.staticTexts[page == "updates" ? "Affects all 4 assistants on Mac mini." : shared], "whom a change on \(page) affects")
            shot("s20-en-four-" + page)
            if page == "accounts" {
                need(element("providers.add"), "Add a provider on Accounts and keys")
                need(element("providers.manage.openRouter"), "OpenRouter on Accounts and keys").tap()
                need(app.buttons["Replace the key"], "OpenRouter's own page")
                back()
            }
            back()
            need(app.navigationBars["Settings"], "back from \(page) to Settings")
        }
        launch(["-screen", "settings", "-page", "assistants"], assistants: 4)
        need(app.navigationBars["Assistants"], "the Assistants page")
        shot("s20-en-four-assistants")
        // The assistant's own pages say nothing of the others.
        launch(["-screen", "settings", "-page", "memory"], assistants: 4)
        need(app.navigationBars["Context"], "the Context page")
        XCTAssertFalse(element("settings.reach").exists)
        back()
        need(app.navigationBars["Settings"], "back from Context to Settings")
        row("model").tap()
        need(element("settings.row.accounts"), "the way to Accounts and keys from the Provider page")
        XCTAssertFalse(element("providers.add").exists, "a provider is added from an assistant's own page")
    }

    /// A phone is removed from all the computer's assistants at once: an extra
    /// assistant's page only says where.
    func test9AnotherAssistantsConnectionPointsToTheFirstForThePhones() {
        launch(["-screen", "chat"], assistants: 4)
        need(element("chat.title"), "the chat").tap()
        need(app.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", "Health")).firstMatch, "Health in the list").tap()
        need(element("chat.settings"), "Health's Settings").tap()
        row("connection").tap()
        need(app.navigationBars["Connection"], "Connection")
        need(app.staticTexts["To see or remove connected phones, open the settings of Bree."], "where the phones are")
        XCTAssertFalse(app.buttons["Remove…"].exists, "a phone can be removed from here")
        need(element("connection.relays.footer"), "the assistant's own connection")
        shot("s24-en-four-connection-extra")
    }

    func test8FourAssistantsInItalian() {
        launch(["-screen", "settings"], language: "it", assistants: 4)
        need(app.navigationBars["Impostazioni"], "Impostazioni")
        header("Questo assistente")
        shot("s21-it-four-top")
        row("accounts")
        header("Questo computer")
        row("notifications")
        header("Questo iPhone")
        shot("s22-it-four-bottom")
        launch(["-screen", "settings", "-page", "accounts"], language: "it", assistants: 4)
        need(app.navigationBars["Account e chiavi"], "Account e chiavi")
        need(app.staticTexts["Le modifiche valgono anche per gli altri assistenti su Mac mini, tranne quelli con un'impostazione propria."],
             "whom a change affects, in Italian")
        shot("s23-it-four-accounts")
    }

    /// The licences of others' software come with the app, each with its text,
    /// in the page's order and really on the screen.
    func testLicencesShowTheTextsThatComeWithTheApp() {
        launch(["-screen", "settings", "-page", "about"])
        need(element("about.licences"), "Licences on About").tap()
        need(app.navigationBars["Licences"], "the Licences page")
        for words in ["Timechain Software Initiative", "Pieter Wuille", "The SwiftCrypto Project licenses", "derivation of various files from SwiftNIO",
                      "Grant of Copyright License"] {
            let text = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch
            for _ in 0..<20 where !(text.exists && text.isHittable) { app.swipeUp(velocity: .slow) }
            XCTAssertTrue(text.exists && text.isHittable, "missing in the licences: \(words)")
        }
        back()
        need(app.navigationBars["About"], "back to About")
    }
}
