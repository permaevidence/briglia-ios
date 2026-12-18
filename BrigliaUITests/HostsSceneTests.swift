import XCTest

/// (Host picker, plan `PHONE_OR_HOST_PICKER_PLAN.md` v4, §4.2) the Hosted by
/// page against the real Briglia CLI in the private laboratory
/// (`BRIGLIA_LAB_SCENES=hosts tools/lab-scenes.sh`): OpenRouter's priced
/// listing comes from the laboratory's fake providers
/// (tools/lab/fake_providers.py, its answer set by a step word), the computer
/// runs in a sandbox that refuses every connection off the loopback
/// interface, the key is made up and carries the leak canary's marker.
///
/// With `BRIGLIA_LAB_HOSTS_OLD=1` (an older laboratory CLI, which answers the
/// listing form with its ordinary section): the reduced page only.
final class HostsSceneTests: XCTestCase {
    private var steps: URL!
    private var shots: URL?
    private var step = 0
    private let app = XCUIApplication()

    // MARK: Helpers (as ProviderSceneTests)

    private func computer(_ word: String, timeout: TimeInterval = 90) throws -> String {
        step += 1
        let request = steps.appendingPathComponent("\(step).request")
        let answer = steps.appendingPathComponent("\(step).answer")
        try Data(word.utf8).write(to: request, options: .atomic)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = try? Data(contentsOf: answer), let text = String(data: data, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                XCTAssertFalse(trimmed.hasPrefix("ERROR"), "the computer could not do \"\(word)\": \(trimmed)")
                return trimmed
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTFail("the computer did not answer \"\(word)\"")
        return ""
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func labelled(_ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)).firstMatch
    }

    private func shot(_ name: String) {
        guard let shots else { return }
        if app.keyboards.count > 0 {
            app.typeText("\n")
            let deadline = Date().addingTimeInterval(3)
            while app.keyboards.count > 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        }
        Thread.sleep(forTimeInterval: 0.6)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: shots.appendingPathComponent(name + ".png"))
    }

    private func scene(_ text: String) { print("SCENE \(text)") }

    @discardableResult
    private func need(_ item: XCUIElement, _ what: String, timeout: TimeInterval = 30) -> XCUIElement {
        if !item.waitForExistence(timeout: timeout) {
            shot("zz-missing-" + what.replacingOccurrences(of: " ", with: "-"))
            print("SCREEN when \(what) was missing:\n" + app.debugDescription)
            XCTFail("not found: \(what)")
        }
        return item
    }

    private func back(_ times: Int = 1) {
        for _ in 0..<times {
            let button = app.navigationBars.buttons.element(boundBy: 0)
            if button.waitForExistence(timeout: 10) { button.tap() }
            Thread.sleep(forTimeInterval: 0.8)
        }
    }

    @discardableResult
    private func answered(_ what: String, mustSucceed: Bool = true) -> String {
        Thread.sleep(forTimeInterval: 1.5)
        let note = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'remote.press'")).firstMatch
        need(note, what + " answered", timeout: 90)
        let deadline = Date().addingTimeInterval(90)
        while note.identifier == "remote.press.waiting", Date() < deadline { Thread.sleep(forTimeInterval: 0.5) }
        let word = note.identifier == "remote.press.ok" ? "ok" : "failed"
        if mustSucceed && word != "ok" {
            shot("zz-refused-" + what.replacingOccurrences(of: " ", with: "-"))
            XCTFail("the computer did not do \(what): \(note.label)")
        }
        return word
    }

    private func type(_ identifier: String, _ text: String) {
        let field = need(element(identifier), identifier)
        field.tap()
        field.typeText(text)
    }

    private func gone(_ item: XCUIElement, timeout: TimeInterval = 60) {
        let deadline = Date().addingTimeInterval(timeout)
        while item.exists, Date() < deadline { Thread.sleep(forTimeInterval: 0.3) }
    }

    /// Waits until the element is enabled (a choice comes back once the page
    /// has a reading of the computer it may act on).
    private func enabled(_ item: XCUIElement, _ what: String, timeout: TimeInterval = 60) {
        need(item, what, timeout: timeout)
        let deadline = Date().addingTimeInterval(timeout)
        while !item.isEnabled, Date() < deadline { Thread.sleep(forTimeInterval: 0.3) }
        XCTAssertTrue(item.isEnabled, "\(what) never became possible")
    }

    private func selected(_ identifier: String, timeout: TimeInterval = 60) -> Bool {
        let item = element(identifier)
        let deadline = Date().addingTimeInterval(timeout)
        while !(item.exists && item.isSelected), Date() < deadline { Thread.sleep(forTimeInterval: 0.3) }
        return item.exists && item.isSelected
    }

    private func launch(_ language: String) {
        app.terminate()
        app.launchArguments = ["-link", "live", "-AppleLanguages", "(\(language))", "-AppleLocale", language == "it" ? "it_IT" : "en_US"]
        LiveLaunch.guarded(app)
        if let control = ProcessInfo.processInfo.environment["BRIGLIA_LAB_LOG_CONTROL"] {
            app.launchArguments += ["-labLogControl", control]
        }
        app.launch()
    }

    private func openProviderPage(_ settings: String) {
        need(element("chat.settings"), "the chat's Settings", timeout: 60).tap()
        need(app.navigationBars[settings], "Settings")
        gone(element("remote.reading"))
        need(element("settings.row.model"), "the Provider row").tap()
        need(element("providers.add"), "the Provider page's Add a provider", timeout: 60)
    }

    /// Paired, OpenRouter added with a made-up key and in use (its preset
    /// model, the preset company pinned automatically after the computer's
    /// check against the laboratory's listing).
    private func pairedOnOpenRouter() throws {
        launch("en")
        need(element("welcome.scan"), "the welcome screen", timeout: 60).tap()
        let code = try computer("pair")
        XCTAssertTrue(code.hasPrefix("briglia://pair?"), "the computer gave no pairing code: \(code)")
        type("pairing.code", code)
        element("pairing.connect").tap()
        need(element("paired.start"), "the paired screen", timeout: 90).tap()
        openProviderPage("Settings")
        element("providers.add").tap()
        need(element("providers.kind.openRouter"), "Add a provider").tap()
        type("key.field", "sk-lab-CANARYKEY-openrouter-0000-OR42")
        element("key.save").tap()
        answered("the OpenRouter key")
        need(element("key.useNow"), "Use OpenRouter now", timeout: 30).tap()
        answered("the switch to OpenRouter")
        back(2)
        need(element("provider.hostedBy"), "the Hosted by row", timeout: 60)
    }

    // MARK: The scenes

    func testHostedBy() throws {
        guard let folder = ProcessInfo.processInfo.environment["BRIGLIA_LAB_STEPS"] else {
            throw XCTSkip("the laboratory is not running: run this through BRIGLIA_LAB_SCENES=hosts tools/lab-scenes.sh")
        }
        steps = URL(fileURLWithPath: folder)
        shots = ProcessInfo.processInfo.environment["BRIGLIA_LAB_SHOTS"].map { URL(fileURLWithPath: $0) }
        continueAfterFailure = false
        if ProcessInfo.processInfo.environment["BRIGLIA_LAB_HOSTS_OLD"] == "1" { return try olderComputer() }
        try pairedOnOpenRouter()

        // 1. The Provider page: the Hosted by row says the current choice.
        need(labelled("Together · recommended"), "the Hosted by row's subtitle", timeout: 60)
        shot("h01-en-provider-hosted-by-subtitle")
        scene("H1 the Provider page's Hosted by row says the current choice (Together · recommended), from the ordinary document")

        // 2. The page: loading, then the list.
        _ = try computer("hosts-slow")
        element("provider.hostedBy").tap()
        need(element("hosts.asking"), "Asking OpenRouter…", timeout: 30)
        shot("h02-en-hosts-loading")
        _ = try computer("hosts-normal")
        need(element("hosts.row.deepinfra"), "the companies", timeout: 60)
        XCTAssertTrue(selected("hosts.recommended"), "Recommended is not marked as the current choice")
        XCTAssertFalse(element("hosts.row.together").exists, "the preset company is listed again below Recommended")
        need(labelled("slower than usual"), "the slower-than-usual company")
        need(labelled("$0.13 in · $0.44 out per 1M tokens"), "Together's prices on Recommended")
        need(labelled("about 85 tokens/s"), "Together's speed")
        shot("h03-en-hosts-loaded")
        scene("H2 the page asks the computer for OpenRouter's priced list (a spinner while it waits), then lists every company with prices, uptime, context and speed when given")

        // 3. A company, then Let OpenRouter choose, then Recommended.
        enabled(element("hosts.row.deepinfra"), "DeepInfra")
        element("hosts.row.deepinfra").tap()
        answered("DeepInfra")
        XCTAssertTrue(selected("hosts.row.deepinfra"), "DeepInfra is not marked after it was applied")
        shot("h04-en-hosts-deepinfra-chosen")
        enabled(element("hosts.automatic"), "Let OpenRouter choose")
        element("hosts.automatic").tap()
        answered("Let OpenRouter choose")
        XCTAssertTrue(selected("hosts.automatic"), "Let OpenRouter choose is not marked after it was applied")
        shot("h05-en-hosts-automatic")
        enabled(element("hosts.recommended"), "Recommended")
        element("hosts.recommended").tap()
        answered("Recommended")
        XCTAssertTrue(selected("hosts.recommended"), "Recommended is not marked after it was applied")
        scene("H3 DeepInfra, then Let OpenRouter choose, then Recommended, each applied and marked once the computer's reading after it came")

        // 4. A failed listing, then Try again.
        _ = try computer("hosts-fail")
        back()
        element("provider.hostedBy").tap()
        need(labelled("Couldn't get the list from OpenRouter."), "the failed list's words", timeout: 90)
        XCTAssertTrue(element("hosts.recommended").isEnabled, "Recommended is not usable while the list failed")
        shot("h06-en-hosts-list-failed")
        _ = try computer("hosts-normal")
        element("hosts.listTryAgain").tap()
        need(element("hosts.row.deepinfra"), "the companies after Try again", timeout: 90)
        scene("H4 a failed list says so with Try again (Recommended and Let OpenRouter choose still usable); Try again brings the list")

        // 5. A company that stopped running the model after the list.
        enabled(element("hosts.row.deepinfra"), "DeepInfra")
        _ = try computer("hosts-drop")
        element("hosts.row.deepinfra").tap()
        XCTAssertEqual(answered("DeepInfra after it stopped", mustSucceed: false), "failed")
        need(labelled("That company doesn't run this model any more. The list was refreshed."), "the not-served words", timeout: 30)
        gone(element("hosts.row.deepinfra"), timeout: 60)
        XCTAssertFalse(element("hosts.row.deepinfra").exists, "the list was not refreshed")
        shot("h07-en-hosts-not-served")
        _ = try computer("hosts-normal")
        scene("H5 a company that stopped running the model after the list is refused in the app's words; the list is asked again and no longer offers it")

        // 6. Dark.
        _ = try computer("dark")
        back()
        element("provider.hostedBy").tap()
        need(element("hosts.row.deepinfra"), "the companies (dark)", timeout: 90)
        shot("h08-en-dark-hosts")
        back()
        shot("h09-en-dark-provider-page")
        _ = try computer("light")

        // The leak canary, after the key.
        let canary = try computer("canary")
        XCTAssertTrue(canary.hasPrefix("CANARY OK"), "the canary says: \(canary)")

        // 7. Italian.
        launch("it")
        openProviderPage("Impostazioni")
        need(element("provider.hostedBy"), "la riga Ospitato da", timeout: 60)
        shot("h10-it-provider-page")
        element("provider.hostedBy").tap()
        need(element("hosts.row.deepinfra"), "le aziende", timeout: 90)
        need(labelled("$0,13 in entrata · $0,44 in uscita per 1M di token"), "i prezzi in italiano")
        need(labelled("più lento del solito"), "l'azienda più lenta del solito")
        shot("h11-it-hosts-loaded")
        enabled(element("hosts.row.fireworks"), "Fireworks")
        element("hosts.row.fireworks").tap()
        answered("Fireworks")
        XCTAssertTrue(selected("hosts.row.fireworks"), "Fireworks is not marked after it was applied")
        shot("h12-it-hosts-fireworks-chosen")
        _ = try computer("dark")
        shot("h13-it-dark-hosts")
        _ = try computer("light")
        scene("H6 Italian: the page, its prices with a decimal comma, a company chosen; dark")

        // 8. Not OpenRouter: the row is gone.
        let given = try computer("add-voice-key")
        XCTAssertTrue(given.contains("voice key set"), "the laboratory did not set the voice key: \(given)")
        back()
        let labServer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Custom'")).firstMatch
        need(labServer, "the laboratory's own server").tap()
        answered("the switch back")
        gone(element("provider.hostedBy"), timeout: 60)
        XCTAssertFalse(element("provider.hostedBy").exists, "Hosted by is shown for a provider that is not OpenRouter")
        shot("h14-it-not-openrouter")
        scene("H7 with another provider in use there is no Hosted by row")
    }

    /// An older computer: the listing form is answered with the ordinary
    /// section; the page offers Recommended and Let OpenRouter choose, and
    /// says to update the computer.
    private func olderComputer() throws {
        try pairedOnOpenRouter()
        element("provider.hostedBy").tap()
        need(element("hosts.update"), "the update note", timeout: 90)
        XCTAssertFalse(element("hosts.row.deepinfra").exists, "a company is offered by an older computer")
        enabled(element("hosts.automatic"), "Let OpenRouter choose")
        shot("h20-en-older-computer")
        element("hosts.automatic").tap()
        answered("Let OpenRouter choose (older computer)")
        XCTAssertTrue(selected("hosts.automatic"), "Let OpenRouter choose is not marked after it was applied")
        shot("h21-en-older-computer-automatic")
        _ = try computer("dark")
        shot("h22-en-dark-older-computer")
        _ = try computer("light")
        let canary = try computer("canary")
        XCTAssertTrue(canary.hasPrefix("CANARY OK"), "the canary says: \(canary)")
        launch("it")
        openProviderPage("Impostazioni")
        element("provider.hostedBy").tap()
        need(element("hosts.update"), "la nota di aggiornamento", timeout: 90)
        shot("h23-it-older-computer")
        scene("H8 an older computer: Recommended and Let OpenRouter choose only, with the update note (EN/IT, light/dark)")
    }
}
