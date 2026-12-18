import XCTest

/// (QA-fix round) how providers are chosen and changed,
/// for screenshots, against the real Briglia CLI in the private laboratory
/// (`BRIGLIA_LAB_SCENES=providers tools/lab-scenes.sh`). Every key check
/// the computer makes goes to the laboratory's fake providers
/// (tools/lab/fake_providers.py); the computer runs in a sandbox that refuses
/// every connection off the loopback interface; the keys are made up and
/// carry the leak canary's marker. ChatGPT's sign-in is the official one as
/// far as it goes offline: started and cancelled, its browser page never
/// opened.
///
/// English: the Model page and its providers; OpenRouter added with a key
/// (four characters shown), chosen, a model of it chosen, switched back;
/// OpenCode added; ChatGPT's sign-in started and cancelled; a server of your
/// own checked and saved; dark shots. Italian: the same pages again, a
/// switch to OpenRouter and back.
final class ProviderSceneTests: XCTestCase {
    private var steps: URL!
    private var shots: URL?
    private var step = 0
    private let app = XCUIApplication()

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
        // The keyboard is put away first: a screenshot shows its place blank.
        // (A return in these fields submits nothing: none has an action.)
        if app.keyboards.count > 0 {
            app.typeText("\n")
            let deadline = Date().addingTimeInterval(3)
            while app.keyboards.count > 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        }
        Thread.sleep(forTimeInterval: 0.6)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: shots.appendingPathComponent(name + ".png"))
    }

    private func scene(_ text: String) { print("SCENE \(text)") }

    /// Waits for an element; when it never comes, the screen is kept and
    /// described before the test fails.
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

    /// The computer's last word on a press: "ok" or "failed".
    @discardableResult
    private func answered(_ what: String, title: String? = nil, mustSucceed: Bool = true) -> String {
        // (The page's note is the latest press's: give the new press a
        // moment to replace the one before it.)
        Thread.sleep(forTimeInterval: 1.5)
        // (Codex round 1, note) with a title: that press's own note, not
        // another one on the page (a key-add note stays beside a switch's).
        let match = title.map { NSPredicate(format: "identifier BEGINSWITH 'remote.press' AND label BEGINSWITH %@", $0) }
            ?? NSPredicate(format: "identifier BEGINSWITH 'remote.press'")
        let note = app.descendants(matching: .any).matching(match).firstMatch
        need(note, what + " answered", timeout: 90)
        // A waiting note is the computer still on it: wait for its last word.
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

    private func launch(_ language: String) {
        app.terminate()
        app.launchArguments = ["-link", "live", "-AppleLanguages", "(\(language))", "-AppleLocale", language == "it" ? "it_IT" : "en_US"]
        LiveLaunch.guarded(app)
        if let control = ProcessInfo.processInfo.environment["BRIGLIA_LAB_LOG_CONTROL"] {
            app.launchArguments += ["-labLogControl", control]
        }
        app.launch()
    }

    private func openModelPage(_ settings: String, _ model: String) {
        need(element("chat.settings"), "the chat's Settings", timeout: 60).tap()
        need(app.navigationBars[settings], "Settings")
        gone(element("remote.reading"))
        // (Settings layout, 2026-11-30) the row, by its identifier, says
        // "Provider" in the run's language.
        let row = need(element("settings.row.model"), "the Provider row")
        XCTAssertTrue(app.staticTexts[model].firstMatch.exists, "the Provider row does not say \(model)")
        row.tap()
        need(element("providers.add"), "the Provider page's Add a provider", timeout: 60)
    }

    private func gone(_ item: XCUIElement, timeout: TimeInterval = 60) {
        let deadline = Date().addingTimeInterval(timeout)
        while item.exists, Date() < deadline { Thread.sleep(forTimeInterval: 0.3) }
    }

    /// The provider's row on the Model page: its choice button, by its name.
    private func providerRow(_ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
    }

    func testChoosingAndChangingProviders() throws {
        guard let folder = ProcessInfo.processInfo.environment["BRIGLIA_LAB_STEPS"],
              let server = ProcessInfo.processInfo.environment["BRIGLIA_LAB_SERVER_URL"] else {
            throw XCTSkip("the laboratory is not running: run this through BRIGLIA_LAB_SCENES=providers tools/lab-scenes.sh")
        }
        steps = URL(fileURLWithPath: folder)
        shots = ProcessInfo.processInfo.environment["BRIGLIA_LAB_SHOTS"].map { URL(fileURLWithPath: $0) }
        continueAfterFailure = false
        launch("en")

        // Paired (by the pasted code).
        need(element("welcome.scan"), "the welcome screen", timeout: 60).tap()
        let code = try computer("pair")
        XCTAssertTrue(code.hasPrefix("briglia://pair?"), "the computer gave no pairing code: \(code)")
        type("pairing.code", code)
        element("pairing.connect").tap()
        need(element("paired.start"), "the paired screen", timeout: 90).tap()

        // 1. The Model page: the providers and the one in use.
        openModelPage("Settings", "Provider")
        shot("p01-en-model-page")
        scene("P1 the Model page: the computer's providers, the one in use marked")

        // 2. OpenRouter, with a key: only its last four characters come back.
        element("providers.add").tap()
        need(element("providers.kind.openRouter"), "Add a provider")
        shot("p02-en-add-provider")
        element("providers.kind.openRouter").tap()
        need(element("key.field"), "the key field")
        shot("p03-en-openrouter-key-empty")
        type("key.field", "sk-lab-CANARYKEY-openrouter-0000-OR42")
        shot("p04-en-openrouter-key-typed")
        element("key.save").tap()
        answered("the OpenRouter key")
        // (Q1) saved: use it now, or keep the provider in use.
        need(element("key.useNow"), "Use OpenRouter now", timeout: 30)
        XCTAssertTrue(element("key.keep").exists, "no Keep the current provider")
        XCTAssertEqual(element("key.useNow").label, "Use OpenRouter now")
        shot("p05-en-openrouter-key-saved-use-or-keep")
        scene("P2 OpenRouter added with a made-up key; the computer checked it with the fake provider; Use now or Keep offered")

        // 3. "Use OpenRouter now": the computer's answer on the page.
        element("key.useNow").tap()
        answered("the switch to OpenRouter", title: "Switch to OpenRouter")
        gone(element("key.useNow"), timeout: 10)
        XCTAssertFalse(element("key.useNow").exists, "Use now is still offered after it was used")
        shot("p06-en-switched-to-openrouter-from-key-page")
        back(2)
        need(providerRow("OpenRouter"), "OpenRouter on the Model page", timeout: 60)
        XCTAssertTrue(providerRow("OpenRouter").isSelected, "OpenRouter is not the provider in use after Use now")
        // Its own page: the key, by its last four characters only.
        need(element("providers.manage.openrouter"), "OpenRouter's Manage").tap()
        need(labelled("OR42"), "the key's last four characters", timeout: 60)
        XCTAssertFalse(labelled("CANARYKEY").exists, "the key is shown")
        shot("p07-en-openrouter-page-key")
        back()
        let header = app.staticTexts["With OpenRouter"].firstMatch
        need(header, "OpenRouter's models", timeout: 60)
        // 4. A model of OpenRouter's chosen, from the model's menu (settings
        //    layout, 2026-11-30: a compact menu, no longer a long list).
        let menu = need(element("provider.model"), "the model's menu", timeout: 30)
        let inUse = menu.value as? String ?? ""
        menu.tap()
        shot("p08-en-openrouter-models")
        let candidates = ["GPT-6 Luna", "GPT-6 Sol", "Kimi K3", "GLM 5.3", "DeepSeek V4.1 Flash"]
        var chose = false
        for name in candidates where !inUse.hasPrefix(name) {
            let item = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
            if item.waitForExistence(timeout: 2) { item.tap(); chose = true; break }
        }
        XCTAssertTrue(chose, "no other OpenRouter model could be chosen (in use: \(inUse))")
        answered("the model change", title: "Model: ")
        shot("p09-en-openrouter-model-chosen")
        scene("P3 OpenRouter in use and one of its models chosen: the computer's answers on the page")

        // 5. Back to the laboratory's own server. The computer has no OpenAI
        //    key for voice and images yet: it refuses, and the app says why
        //    in its own words (Q3, option A). The laboratory then gives the
        //    computer that key (a made-up one) and the switch back is made.
        let labServer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Custom'")).firstMatch
        need(labServer, "the laboratory's own server on the Model page").tap()
        XCTAssertEqual(answered("the switch back", title: "Switch to Custom endpoint", mustSucceed: false), "failed",
                       "the computer took a server without its voice-and-images key")
        let own = "Your computer needs its OpenAI key for voice and images before it can use this. Add it on the computer, in briglia menu."
        need(labelled(own), "the app's words for the refusal", timeout: 15)
        XCTAssertFalse(labelled("This lane needs").exists, "the computer's own sentence is still shown")
        shot("p10a-en-switch-back-refused-needs-voice-key")
        let given = try computer("add-voice-key")
        XCTAssertTrue(given.contains("voice key set"), "the laboratory did not set the voice key: \(given)")
        labServer.tap()
        answered("the switch back", title: "Switch to Custom endpoint")
        shot("p10-en-switched-back")
        scene("P4 the switch back refused in the app's words (no voice-and-images key), then made once the computer had that key")

        // 6. OpenCode: a model OpenCode does not have is refused (Q2's
        //    words); then one it has, and "Keep the current provider".
        element("providers.add").tap()
        need(element("providers.kind.openCode"), "Add a provider").tap()
        need(labelled("Exact OpenCode model id, e.g. kimi-k3"), "OpenCode's model hint")
        type("key.field", "sk-lab-CANARYKEY-opencode-0000-OC77")
        type("key.model", "lab-model-a")
        shot("p11-en-opencode-key-typed")
        element("key.save").tap()
        XCTAssertEqual(answered("the OpenCode key, wrong model", mustSucceed: false), "failed", "a model OpenCode does not have was accepted")
        need(labelled("Your computer did not accept this key or model name. Check the model name."), "OpenCode's refusal words", timeout: 15)
        shot("p12-en-opencode-model-refused")
        type("key.field", "sk-lab-CANARYKEY-opencode-0000-OC77")
        let modelField = element("key.model")
        modelField.tap()
        modelField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 20))
        modelField.typeText("kimi-k3")
        element("key.save").tap()
        answered("the OpenCode key")
        need(element("key.keep"), "Keep the current provider", timeout: 30)
        shot("p13-en-opencode-saved-use-or-keep")
        element("key.keep").tap()
        gone(element("key.keep"), timeout: 10)
        XCTAssertFalse(element("key.useNow").exists, "Use now is still offered after Keep")
        shot("p14-en-opencode-kept-current")
        back(2)
        XCTAssertFalse(providerRow("OpenCode").isSelected, "Keep switched to OpenCode")

        // 7. ChatGPT: the official sign-in, started and cancelled (offline:
        //    the browser page is never opened).
        element("providers.add").tap()
        need(element("providers.kind.chatGPT"), "Add a provider").tap()
        need(element("chatgpt.start"), "Start signing in", timeout: 30)
        shot("p15-en-chatgpt-sign-in")
        element("chatgpt.start").tap()
        need(element("chatgpt.cancel"), "the sign-in started", timeout: 60)
        shot("p16-en-chatgpt-waiting")
        element("chatgpt.cancel").tap()
        need(element("chatgpt.start"), "Start offered again", timeout: 60)
        back(2)
        scene("P5 OpenCode: a wrong model refused in Q2's words, then saved and kept; ChatGPT's official sign-in started and cancelled")

        // 8. A server of your own: its address, an optional key, its models.
        element("providers.add").tap()
        need(element("providers.kind.server"), "Add a provider").tap()
        type("server.name", "Home lab")
        type("server.address", server)
        type("server.key", "sk-lab-CANARYKEY-server-0000-SV55")
        shot("p17-en-server-form")
        element("server.check").tap()
        let found = app.buttons["lab-model-a"].firstMatch
        need(found, "the server's models", timeout: 90)
        found.tap()
        shot("p18-en-server-checked")
        element("server.save").tap()
        need(element("remote.press.ok"), "the server saved", timeout: 90)
        shot("p19-en-server-saved")
        back(2)
        need(providerRow("Home lab"), "the saved server on the Model page", timeout: 60)
        shot("p20-en-model-page-all-providers")
        scene("P6 a server of your own checked (its models found) and saved")

        // The leak canary, right after every key was typed.
        let canary = try computer("canary")
        XCTAssertTrue(canary.hasPrefix("CANARY OK"), "the canary says: \(canary)")

        // 9. Dark.
        _ = try computer("dark")
        shot("p21-en-dark-model-page")
        element("providers.add").tap()
        need(element("providers.kind.openRouter"), "Add a provider")
        shot("p22-en-dark-add-provider")
        element("providers.kind.openRouter").tap()
        need(labelled("OR42"), "OpenRouter's page with its key", timeout: 30)
        shot("p23-en-dark-openrouter-page")
        back(2)
        _ = try computer("light")

        // 10. Italian: the same pages, a switch to OpenRouter and back.
        launch("it")
        openModelPage("Impostazioni", "Fornitore")
        shot("p30-it-model-page")
        element("providers.add").tap()
        need(element("providers.kind.openRouter"), "Aggiungi un fornitore")
        shot("p31-it-add-provider")
        element("providers.kind.openRouter").tap()
        need(labelled("OR42"), "la pagina di OpenRouter con la chiave", timeout: 30)
        shot("p32-it-openrouter-page")
        back()
        element("providers.kind.openCode").tap()
        need(labelled("OC77"), "la pagina di OpenCode con la chiave", timeout: 30)
        shot("p33-it-opencode-page")
        back()
        element("providers.kind.chatGPT").tap()
        need(element("chatgpt.start"), "Accedi", timeout: 30)
        shot("p34-it-chatgpt-sign-in")
        element("chatgpt.start").tap()
        need(element("chatgpt.cancel"), "l'accesso avviato", timeout: 60)
        shot("p35-it-chatgpt-waiting")
        element("chatgpt.cancel").tap()
        need(element("chatgpt.start"), "Accedi di nuovo", timeout: 60)
        back()
        element("providers.kind.server").tap()
        need(element("server.name"), "il modulo del server")
        shot("p36-it-server-form")
        back()
        // OpenAI: its model hint, then "use now" / "keep", in Italian.
        element("providers.kind.openAI").tap()
        need(labelled("Nome esatto del modello, per esempio gpt-6-luna"), "il suggerimento del modello OpenAI")
        type("key.field", "sk-lab-CANARYKEY-openai-0000-OA31")
        type("key.model", "gpt-6-luna")
        shot("p36b-it-openai-key-typed")
        element("key.save").tap()
        answered("la chiave OpenAI")
        need(element("key.useNow"), "Usa OpenAI adesso", timeout: 30)
        XCTAssertEqual(element("key.useNow").label, "Usa OpenAI adesso")
        shot("p36c-it-openai-saved-use-or-keep")
        element("key.keep").tap()
        gone(element("key.keep"), timeout: 10)
        back(2)
        // (Codex round 1, note) "Tieni" switched nothing: OpenAI is not in use.
        need(providerRow("OpenAI"), "OpenAI sul Modello", timeout: 60)
        XCTAssertFalse(providerRow("OpenAI").isSelected, "Keep switched to OpenAI")
        providerRow("OpenRouter").tap()
        answered("il passaggio a OpenRouter", title: "Passa a OpenRouter")
        shot("p37-it-switched-to-openrouter")
        let labServerIT = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Custom'")).firstMatch
        need(labServerIT, "il server del laboratorio").tap()
        answered("il ritorno", title: "Passa a Custom endpoint")
        shot("p38-it-switched-back")
        _ = try computer("dark")
        shot("p39-it-dark-model-page")
        _ = try computer("light")
        scene("P7 Italian: the pages again; switched to OpenRouter and back; dark")
    }
}
