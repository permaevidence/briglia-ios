import XCTest

/// The real app in the simulator against the real Briglia CLI in a private
/// laboratory (`tools/lab-scenes.sh` starts the CLI's relay, a fake model
/// and the assistant, and does on the computer what this test asks for).
///
/// It drives the interface the way a user would: the pairing screen with
/// the code as text (the simulator has no camera), the chat, the read-only
/// chat of an assistant the phone is no longer connected to, Settings.
/// What happens on the computer is asked for through files in the
/// laboratory's folder: `<n>.request` holds one word, the script answers in
/// `<n>.answer`.
///
/// The scenes, in order:
/// 1. a text that is not a pairing code is refused in plain words; the
///    code of `briglia phone pair` pairs the phone; the computer lists it;
/// 2. a text is sent, received by the computer and answered;
/// 3. **Remove** on the computer: the chat stays readable, nothing can be
///    typed;
/// 4. paired again with a new code of the same assistant: the chat is
///    there, above, and goes on;
/// 5. **Remove and erase** on the computer: the chat is gone;
/// 6. paired again, then **Reset phone link** on the computer and "Forget"
///    on the phone: a code of the computer's new identity starts an empty
///    chat; the old one is kept apart, readable;
/// 7. **the answer to a pairing request never reaches the phone**: the
///    phone is removed plainly (its chat stays), asks to be paired again
///    while the assistant is held still, and the app is ended while it says
///    "connecting…". The assistant goes on, takes the request (the computer
///    lists the phone) and the phone is **removed and erased** there. The
///    app, started again, is not paired and asks for nothing; it takes the
///    farewell that waited at the relay and erases the chat it kept of the
///    earlier pairing. The chat of the other identity stays.
final class LabScenesTests: XCTestCase {
    private var steps: URL!
    private var shots: URL?
    /// The requests are numbered through both tests of a run.
    private static var step = 0
    private let app = XCUIApplication()
    /// This CLI sends the list of its assistants (released ones up to 0.2.86 don't).
    private let lists = ProcessInfo.processInfo.environment["BRIGLIA_LAB_LIST"] == "1"

    /// Asks the script to do something on the computer; gives its answer.
    private func computer(_ word: String, timeout: TimeInterval = 90) throws -> String {
        LabScenesTests.step += 1
        let step = LabScenesTests.step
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

    private func shot(_ name: String) {
        guard let shots else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: shots.appendingPathComponent(name + ".png"))
    }

    /// Scrolls the chat up (at most eight times) until the element is there.
    private func scrolledUp(to element: XCUIElement) -> Bool {
        for _ in 0..<8 {
            if element.exists { return true }
            app.swipeDown()
        }
        return element.exists
    }

    private func scene(_ text: String) {
        print("SCENE \(text)")
    }

    private func gone(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 60) {
        let absent = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: element)
        XCTAssertEqual(XCTWaiter().wait(for: [absent], timeout: timeout), .completed, what)
    }

    /// Types a pairing code into the pairing screen and connects.
    private func enterCode(_ code: String) {
        let field = element("pairing.code")
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the pairing screen does not offer the code as text")
        field.tap()
        field.typeText(code)
        element("pairing.connect").tap()
    }

    private func send(_ text: String) {
        let composer = element("composer.text")
        XCTAssertTrue(composer.waitForExistence(timeout: 60), "there is no composer")
        composer.tap()
        composer.typeText(text)
        XCTAssertTrue(element("chat.ai").waitForExistence(timeout: 10), "the AI line is hidden while a message is typed")
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 30), "the sent text is not in the chat")
    }

    private func laboratory(language: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["BRIGLIA_LAB_STEPS"] else {
            throw XCTSkip("the laboratory is not running: run this through tools/lab-scenes.sh")
        }
        steps = URL(fileURLWithPath: folder)
        shots = ProcessInfo.processInfo.environment["BRIGLIA_LAB_SHOTS"].map { URL(fileURLWithPath: $0) }
        continueAfterFailure = false
        app.launchArguments = ["-link", "live", "-AppleLanguages", "(\(language))", "-AppleLocale", language == "it" ? "it_IT" : "en_US"]
        LiveLaunch.guarded(app)
        // (Fourth slice, round 1, R8) a control line the app logs at start,
        // so the canary can prove its log collection sees the app's lines.
        if let control = ProcessInfo.processInfo.environment["BRIGLIA_LAB_LOG_CONTROL"] {
            app.launchArguments += ["-labLogControl", control]
        }
        // (Fifth slice) files on the loopback seam (no file host at all: they
        // go through the relays), a prepared photo for "Choose a file" and a
        // prepared voice note for the recorder (no microphone).
        if let files = ProcessInfo.processInfo.environment["BRIGLIA_LAB_FILES"] {
            app.launchArguments += ["-labPickFile", files + "/lab-photo.png", "-labVoiceFile", files + "/lab-voice.m4a"]
        }
        app.launch()
    }

    /// The same screens in Italian, on a phone that was never paired, and
    /// "Delete this chat" from the Settings of a chat that is no longer
    /// connected. It runs first (the tests of a class run in the order of
    /// their names) and leaves the phone as it found it: with nothing.
    func test1ItalianScreensAndDeletingAKeptChat() throws {
        try laboratory(language: "it")
        XCTAssertTrue(element("welcome.scan").waitForExistence(timeout: 60), "a phone that was never paired does not show the welcome screen")
        shot("40-it-welcome-live")
        element("welcome.scan").tap()
        enterCode("ciao")
        let problem = element("pairing.problem")
        XCTAssertTrue(problem.waitForExistence(timeout: 15))
        XCTAssertEqual(problem.label, "Questo non è un codice di abbinamento Briglia.")
        shot("41-it-not-a-code")
        let field = element("pairing.code")
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4))
        gone(problem, "the line about a refused code is still there under an emptied field", timeout: 10)
        enterCode(try computer("pair"))
        XCTAssertTrue(element("paired.start").waitForExistence(timeout: 90), "the phone was not paired")
        shot("42-it-paired")
        element("paired.start").tap()
        XCTAssertTrue(element("composer.text").waitForExistence(timeout: 30))
        shot("43-it-chat-empty")
        _ = try computer("remove")
        XCTAssertTrue(element("chat.scan").waitForExistence(timeout: 90), "the phone did not learn that it was removed")
        shot("44-it-no-longer-connected")
        // The Settings of a chat that is no longer connected: its name,
        // and "Delete this chat", which asks first.
        element("chat.settings").tap()
        let delete = element("connection.delete")
        XCTAssertTrue(delete.waitForExistence(timeout: 15), "a kept chat's Settings do not offer to delete it")
        shot("45-it-kept-chat-settings")
        delete.tap()
        let confirm = app.buttons["Elimina"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 15))
        shot("46-it-delete-question")
        confirm.tap()
        XCTAssertTrue(element("welcome.scan").waitForExistence(timeout: 60), "after the chat was deleted the app does not start over")
        scene("0 Italian screens; a kept chat deleted on the phone: nothing is left, the welcome screen is back")
    }

    /// (Third slice) Status and Settings are the real computer's (its
    /// `state` document), and a press is one of its requests, answered in
    /// place: Status says when the computer said it and offers no Stop while
    /// nothing runs; "Use helpers" is turned off and back on (each time the
    /// computer's own value comes back); "Free up memory now" and Spending
    /// show what the computer answered.
    private func settingsAndStatusScene() throws {
        element("chat.settings").tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 30), "Settings did not open")
        gone(element("remote.reading"), "Settings never had the computer's state", timeout: 60)
        shot("50-live-settings")
        app.staticTexts["Status"].firstMatch.tap()
        XCTAssertTrue(element("status.asof").waitForExistence(timeout: 60), "Status does not say when the computer said it")
        XCTAssertFalse(app.buttons["Stop all work…"].exists, "Stop is offered while nothing runs")
        // The laboratory's computer never looks for updates by itself (a
        // development build): the update card says so, offers to look, and
        // offers no update.
        let headline = element("status.update.headline")
        if headline.waitForExistence(timeout: 15) {
            XCTAssertEqual(headline.label, "No update check yet.")
            XCTAssertEqual(element("status.update.check").label, "Look for an update")
            XCTAssertFalse(element("status.update.action").exists, "an update is offered while none is known")
        } else {
            // (QA-fix round, QF7) a CLI before 0.2.84 sends its line only.
            XCTAssertFalse(lists, "Status has no update card although the computer sends its list")
            XCTAssertTrue(app.staticTexts["No successful update check yet."].exists,
                          "Status does not say in plain words that updates were not checked yet")
            XCTAssertFalse(app.buttons["Update…"].exists, "Update… is offered while no update is known")
        }
        shot("51-live-status")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // (Settings layout, 2026-11-30) Helpers, Context and Spending are
        // on Advanced.
        element("settings.row.advanced").tap()
        element("settings.row.helpers").tap()
        let helpers = app.switches["Use helpers"].firstMatch
        XCTAssertTrue(helpers.waitForExistence(timeout: 30), "the Helpers page has no switch")
        let before = helpers.value as? String ?? ""
        let flipped = before == "1" ? "0" : "1"
        for (round, expected) in [flipped, before].enumerated() {
            helpers.switches.firstMatch.exists ? helpers.switches.firstMatch.tap() : helpers.tap()
            // The switch shows the wanted value and is disabled while its
            // request waits; enabled again, it shows the computer's value:
            // the old one until the next reading, then the new one.
            let back = NSPredicate(format: "value == %@ AND enabled == true", expected)
            let wait = expectation(for: back, evaluatedWith: helpers)
            XCTAssertEqual(XCTWaiter().wait(for: [wait], timeout: 90), .completed, "the computer's value did not come back as \(expected) (round \(round))")
            let answered = element("remote.press.ok")
            XCTAssertTrue(answered.waitForExistence(timeout: 10), "no done answer is shown (round \(round))")
            // The computer's own reply is shown (its words, English): the
            // CLI's /subagents answers "✅ Subagents OFF …" or "… ON …".
            XCTAssertTrue(answered.label.contains(round == 0 ? (before == "1" ? "OFF" : "ON") : (before == "1" ? "ON" : "OFF")),
                          "the computer's reply to the change is not shown: \(answered.label)")
            if round == 0 { shot("52-live-helpers-changed") }
        }
        XCTAssertEqual(helpers.value as? String, before, "the switch is not back where it was")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        element("settings.row.memory").tap()
        XCTAssertTrue(app.navigationBars["Context"].waitForExistence(timeout: 15), "the Context page did not open")
        let free = app.buttons["Tidy up now"].firstMatch
        XCTAssertTrue(free.waitForExistence(timeout: 30), "the Context page has no Tidy up now row")
        free.tap()
        // (Round 1, note) a done answer, by its identifier: a refusal or
        // "not sent" has another one.
        let freed = element("remote.press.ok")
        XCTAssertTrue(freed.waitForExistence(timeout: 90), "the computer did not do Tidy up now")
        XCTAssertTrue(freed.label.contains("Tidy up now"), "the answer shown is not Tidy up now's: \(freed.label)")
        shot("53-live-memory-freed")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        element("settings.row.spending").tap()
        app.buttons["Show today's and this month's spending"].firstMatch.tap()
        let spending = element("remote.press.ok")
        XCTAssertTrue(spending.waitForExistence(timeout: 60), "the computer did not answer Spending")
        shot("54-live-spending")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        // Back from Advanced to the top level of Settings.
        XCTAssertTrue(element("settings.row.helpers").waitForExistence(timeout: 15), "back from Spending, Advanced is not there")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // (Round 2, RR1; the owner's decision) the assistant's name is the
        // computer's: the phone never renames it by itself. A computer that
        // sends its list of assistants offers Edit. For an older one the
        // page says where to change it. ("Your name" on Advanced is not
        // opened here: by reading.)
        XCTAssertFalse(app.staticTexts["Rename"].exists, "a rename is offered with the real link layer")
        let entry = element("settings.assistantName")
        XCTAssertTrue(entry.waitForExistence(timeout: 15), "the assistant's name is not on the page")
        XCTAssertTrue(entry.label.contains("Bree"), "the computer's name is not shown")
        if lists {
            let edit = expectation(for: NSPredicate(format: "label CONTAINS 'Edit' AND enabled == true"), evaluatedWith: entry)
            XCTAssertEqual(XCTWaiter().wait(for: [edit], timeout: 30), .completed, "Edit is not offered: \(entry.label)")
            XCTAssertFalse(element("settings.nameOnComputer").exists, "the page sends the user to the computer although Edit is there")
        } else {
            XCTAssertTrue(element("settings.nameOnComputer").waitForExistence(timeout: 15), "the page does not say where the name is changed")
            XCTAssertFalse(entry.label.contains("Edit"), "Edit is offered by a computer that can't do it")
        }
        shot("55-live-name")
        try serverWithAKeyScene()
        app.buttons["Done"].firstMatch.tap()
        XCTAssertTrue(element("composer.text").waitForExistence(timeout: 30), "back from Settings, the chat is not there")
        scene("2b Settings and Status read from the computer; a switch changed and changed back; Free up memory and Spending done; the assistant's name " + (lists ? "with Edit" : "read-only, said to be changed on the computer"))
    }

    /// (Fourth slice) A server of one's own with a fake key, against the
    /// laboratory's model server on the loopback interface: "Find models"
    /// asks the real computer (its check sends the key to that server), Save
    /// saves it there, and its page shows four characters of the key and no
    /// more. The key carries the canary marker: the script then scans the
    /// phone and the laboratory for it (`tools/lab-scenes.sh`).
    private func serverWithAKeyScene() throws {
        guard let model = ProcessInfo.processInfo.environment["BRIGLIA_LAB_MODEL_URL"] else {
            return XCTFail("the laboratory gave no model server address")
        }
        element("settings.row.model").tap()
        let add = element("providers.add")
        XCTAssertTrue(add.waitForExistence(timeout: 30), "the Provider page offers no Add a provider")
        add.tap()
        element("providers.kind.server").tap()
        let name = element("server.name")
        XCTAssertTrue(name.waitForExistence(timeout: 15))
        name.tap(); name.typeText("Lab box")
        let address = element("server.address")
        address.tap(); address.typeText(model)
        let key = element("server.key")
        key.tap(); key.typeText("sk-lab-CANARYKEY-fake-0000-WXYZ")
        element("server.check").tap()
        // What came of the check, first (the press note), then its models,
        // which may be below the keyboard and the fold.
        let note = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'remote.press'")).firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 60), "no answer to the server check is shown")
        shot("56-live-server-checked")
        // A model the computer found is a choice row: a button.
        let found = app.buttons["mock-model"].firstMatch
        guard found.waitForExistence(timeout: 15) else {
            return XCTFail("the computer did not find the server's models; the check said: \(note.identifier) \(note.label)")
        }
        found.tap()
        element("server.save").tap()
        let saved = element("remote.press.ok")
        XCTAssertTrue(saved.waitForExistence(timeout: 60), "the computer did not save the server")
        shot("57-live-server-saved")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        // The laboratory's computer has a server of its own already ("Custom
        // endpoint"): the one saved here is found by its name.
        let manages = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'providers.manage.server:'"))
        XCTAssertTrue(manages.firstMatch.waitForExistence(timeout: 60), "no server is listed")
        var opened = false
        for index in 0..<manages.count {
            manages.element(boundBy: index).tap()
            if app.staticTexts["Lab box"].waitForExistence(timeout: 5) || app.otherElements["Lab box"].exists { opened = true; break }
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        XCTAssertTrue(opened, "the saved server is not listed")
        // A labelled value ("Key", "••••WXYZ") may be one element to UI
        // testing: matched on what its label or value contains.
        let four = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS '••••WXYZ' OR value CONTAINS '••••WXYZ'")).firstMatch
        if !four.waitForExistence(timeout: 30) {
            shot("58-live-server-key-missing")
            XCTFail("the page does not show four characters of the key")
        }
        XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'CANARYKEY' OR value CONTAINS 'CANARYKEY'")).firstMatch.exists,
                       "the key is shown")
        shot("58-live-server-key")
        // (Fourth slice, round 1, R8) the leak canary, now, before any scene
        // erases a chat or ends the app: the script scans the phone's
        // container, its log and the laboratory, with its control markers.
        let canary = try computer("canary")
        if ProcessInfo.processInfo.environment["BRIGLIA_LAB_CANARY_PLANT"] == "1" {
            XCTAssertTrue(canary.hasPrefix("CANARY LEAK"), "the canary did not find the marker the laboratory planted: \(canary)")
        } else {
            XCTAssertTrue(canary.hasPrefix("CANARY OK"), "the canary says: \(canary)")
        }
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        scene("2c a server with a fake key: models found and saved by the computer; four characters shown; the canary right after it")
        try signInOfflineScene()
    }

    /// (Fourth slice, round 1, Codex's Q4; round 2, its wording) an offline
    /// start / cancel / refused-finish exercise of Sign in with ChatGPT
    /// against the real computer, which runs with
    /// `BRIGLIA_TEST_SIWC_OFFLINE=1`; the browser page is never opened.
    /// Start gives an attempt; cancel ends it and Start is offered again; a
    /// finish with a made-up address is refused at the computer's state
    /// check (`bad_address`), before any token exchange, so the offline
    /// switch is never reached: this is not a token-exchange test, nor proof
    /// that the offline guard ran.
    /// (Fifth slice) Files, both ways, and a voice note, against the real
    /// computer: a photo with a caption leaves the phone (through the relays:
    /// the laboratory has no file host) and the computer's conversation holds
    /// one message with the caption and the photo; the computer sends a file
    /// (the laboratory model's one tool call) and the phone shows it once it
    /// kept it; a voice note leaves as one, and the computer answers that it
    /// cannot transcribe it (the laboratory has no transcription: no key).
    private func filesScene() throws {
        // Back to the chat (the scenes before end in Settings).
        if app.buttons["Done"].firstMatch.exists { app.buttons["Done"].firstMatch.tap() }
        XCTAssertTrue(element("composer.text").waitForExistence(timeout: 30), "the chat is not there for the files scene")
        // A photo with a caption.
        element("composer.attach").tap()
        app.buttons["Choose a file"].firstMatch.tap()
        XCTAssertTrue(element("composer.file").waitForExistence(timeout: 15), "the chosen file is not in the composer")
        shot("62-live-file-chosen")
        let composer = element("composer.text")
        composer.tap()
        composer.typeText("Here is the lab photo")
        app.buttons["Send"].tap()
        XCTAssertTrue(element("file.photo").waitForExistence(timeout: 30), "the sent photo is not shown in the chat")
        XCTAssertTrue(app.staticTexts["Here is the lab photo"].waitForExistence(timeout: 30), "the caption is not in the chat")
        var held = ""
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            held = try computer("files")
            if held.contains("Here is the lab photo") && held.contains("phone-") { break }
            Thread.sleep(forTimeInterval: 2)
        }
        XCTAssertTrue(held.contains("Here is the lab photo") && held.contains("phone-"),
                      "the computer's conversation does not hold the caption with the photo: \(held)")
        shot("63-live-photo-sent")
        scene("5a a photo with its caption left the phone through the relays; the computer holds ONE message with both: \(held.prefix(120))")

        // The computer sends a file.
        send("LABSENDFILE please send me the file")
        let document = element("file.document")
        XCTAssertTrue(document.waitForExistence(timeout: 120), "the file the computer sent is not shown (kept) on the phone")
        XCTAssertTrue(app.staticTexts["lab-doc.txt"].firstMatch.exists, "the file's name is not shown")
        shot("64-live-file-received")
        scene("5b the computer sent a file (the model's send_document_to_chat): the phone fetched it from the relays, checked, decrypted and kept it, then showed it")

        // A voice note.
        element("composer.attach").waitForExistence(timeout: 5)
        app.buttons["Record a voice note"].tap()
        let sendVoice = app.buttons["Send the voice note"]
        XCTAssertTrue(sendVoice.waitForExistence(timeout: 15), "the recording bar did not open")
        sendVoice.tap()
        // (Media slice) a kept voice note is its bubble, no longer a file row;
        // its one-second tone is encoded as Ogg Opus like the microphone.
        XCTAssertTrue(element("voice.bubble").waitForExistence(timeout: 30), "the voice note is not shown in the chat")
        let notice = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "voice message")).firstMatch
        let answered = notice.waitForExistence(timeout: 120)
        shot("65-live-voice-note")
        XCTAssertTrue(answered, "the computer did not answer for the voice note")
        scene("5c a voice note left as one (class voice, Ogg Opus) and is shown as its bubble; the computer answered that it could not transcribe it (no transcription in the laboratory, no key: no network)")
    }

    private func signInOfflineScene() throws {
        // From Settings: the Model page, where providers are added. (Fifth
        // slice: the scene before it left the Model page with two back taps;
        // that page was still on its way out when its button was looked for,
        // so the scene once thought it was still there. It is now waited out.)
        gone(element("providers.add"), "the Model page of the scene before did not close", timeout: 15)
        let fromSettings = true
        element("settings.row.model").tap()
        let add = element("providers.add")
        XCTAssertTrue(add.waitForExistence(timeout: 30), "the Provider page offers no Add a provider")
        add.tap()
        element("providers.kind.chatGPT").tap()
        let start = element("chatgpt.start")
        XCTAssertTrue(start.waitForExistence(timeout: 30), "the ChatGPT page offers no Start")
        start.tap()
        let cancel = element("chatgpt.cancel")
        XCTAssertTrue(cancel.waitForExistence(timeout: 60), "the computer's sign-in did not start")
        XCTAssertTrue(element("chatgpt.paste").exists)
        shot("59-live-signin-started")
        cancel.tap()
        XCTAssertTrue(element("chatgpt.start").waitForExistence(timeout: 60), "a cancelled sign-in is still offered")
        XCTAssertFalse(element("chatgpt.cancel").exists, "a cancelled sign-in can still be cancelled")
        shot("60-live-signin-cancelled")
        element("chatgpt.start").tap()
        let paste = element("chatgpt.paste")
        XCTAssertTrue(paste.waitForExistence(timeout: 60), "the second sign-in did not start")
        paste.tap()
        paste.typeText("http://localhost:1455/auth/callback?code=lab-fake-code&state=lab-fake-state")
        element("chatgpt.finish").tap()
        let refused = element("remote.press.failed")
        XCTAssertTrue(refused.waitForExistence(timeout: 90), "the computer's refusal of the finish is not shown")
        shot("61-live-signin-refused")
        // Whatever the computer kept of the attempt, nothing can finish it
        // twice: Cancel ends it if it still waits, and Start comes back.
        if element("chatgpt.cancel").waitForExistence(timeout: 10) { element("chatgpt.cancel").tap() }
        XCTAssertTrue(element("chatgpt.start").waitForExistence(timeout: 60), "Start is not offered again after the refused finish")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        if fromSettings { app.navigationBars.buttons.element(boundBy: 0).tap() }
        scene("2d Sign in with ChatGPT, offline start, cancel and refused finish: started, cancelled, started again, a made-up address refused at the computer's state check before any token exchange (not a token-exchange test), Start offered again")
    }

    func test2ScenesAgainstTheRealAssistant() throws {
        try laboratory(language: "en")

        // 1. The pairing screen.
        XCTAssertTrue(element("welcome.scan").waitForExistence(timeout: 60), "a phone that was never paired does not show the welcome screen")
        element("welcome.scan").tap()
        // The screen as it is first seen: an empty field and no complaint.
        let field = element("pairing.code")
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the pairing screen does not offer the code as text")
        let problem = element("pairing.problem")
        XCTAssertFalse(problem.exists, "the pairing screen complains about a code before one was given")
        shot("30-live-paste-the-code")
        enterCode("hello")
        XCTAssertTrue(problem.waitForExistence(timeout: 15), "a text that is no pairing code got no answer")
        XCTAssertEqual(problem.label, "This is not a Briglia pairing code.")
        shot("31-live-not-a-code")
        // The line is about the text that was refused: it goes as soon as
        // that text is changed, and it is not there under an empty field.
        // (Emptied by hand, as a user would.)
        field.tap()
        field.typeText(XCUIKeyboardKey.delete.rawValue)
        gone(problem, "the line about a refused code stays after the text was changed", timeout: 10)
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4))
        XCTAssertFalse(problem.exists, "the line about a refused code is there under an emptied field")
        let first = try computer("pair")
        XCTAssertTrue(first.hasPrefix("briglia://pair?"), "the computer gave no pairing code: \(first)")
        enterCode(first)
        XCTAssertTrue(element("paired.start").waitForExistence(timeout: 90), "the phone was not paired")
        shot("32-live-paired")
        element("paired.start").tap()
        XCTAssertTrue(element("composer.text").waitForExistence(timeout: 30), "the chat did not open")
        let listed = try computer("list")
        XCTAssertTrue(listed.range(of: "[0-9a-f]{8}", options: .regularExpression) != nil, "the computer does not list the phone: \(listed)")
        scene("1 paired by pasted code; the computer lists the phone")

        // 2. A text, received by the computer.
        send("Hello from the lab")
        XCTAssertTrue(app.images["Received by your computer"].waitForExistence(timeout: 60), "the computer did not take the text")
        let answered = app.staticTexts["Lab reply."].waitForExistence(timeout: 90)
        shot("33-live-chat")
        XCTAssertTrue(answered, "the assistant did not answer: see assistant.log")
        scene("2 a text was taken and answered by the assistant")

        // 2b. (Third slice) Settings and Status from the real computer.
        try settingsAndStatusScene()
        // 5a–5c. (Fifth slice) files both ways and a voice note.
        try filesScene()

        // 3. Remove on the computer: the chat stays, read-only.
        _ = try computer("remove")
        XCTAssertTrue(element("chat.scan").waitForExistence(timeout: 90), "the phone did not learn that it was removed")
        XCTAssertTrue(scrolledUp(to: app.staticTexts["Hello from the lab"]), "after a removal on the computer the chat is gone")
        XCTAssertFalse(element("composer.text").exists, "a chat without a pairing can be typed into")
        shot("34-live-no-longer-connected")
        scene("3 removed on the computer: the chat stays readable, nothing can be typed")

        // 4. A new code of the same assistant: the chat is there, and goes on.
        element("chat.scan").tap()
        let second = try computer("pair")
        enterCode(second)
        XCTAssertTrue(element("paired.start").waitForExistence(timeout: 90), "the phone was not paired again")
        element("paired.start").tap()
        XCTAssertTrue(element("composer.text").waitForExistence(timeout: 30))
        XCTAssertTrue(app.staticTexts["Hello from the lab"].waitForExistence(timeout: 30), "paired again with the same assistant, the chat it kept is not shown")
        send("Second pairing")
        // (Fifth slice) the chat is longer now (the files scene): the first
        // text may be above the screen, where a lazy list does not keep it.
        XCTAssertTrue(scrolledUp(to: app.staticTexts["Hello from the lab"]), "the chat it kept is not above the new text")
        shot("35-live-paired-again")
        scene("4 paired again with the same assistant: the chat is there and goes on below")

        // 5. Remove and erase on the computer: the chat is gone.
        _ = try computer("remove-erase")
        XCTAssertTrue(element("welcome.scan").waitForExistence(timeout: 90), "after \"remove and erase\" the app does not start over")
        XCTAssertFalse(app.staticTexts["Hello from the lab"].exists, "after \"remove and erase\" a text of the chat is still shown")
        XCTAssertFalse(app.staticTexts["Second pairing"].exists)
        scene("5 removed and erased on the computer: the chat is gone")

        // 6. Reset phone link on the computer, forget on the phone, a code
        // of the computer's new identity: an empty chat, the old one apart.
        element("welcome.scan").tap()
        enterCode(try computer("pair"))
        XCTAssertTrue(element("paired.start").waitForExistence(timeout: 90), "the phone was not paired a third time")
        element("paired.start").tap()
        XCTAssertFalse(app.staticTexts["Hello from the lab"].exists, "an erased chat came back with a new pairing")
        send("Before the reset")
        XCTAssertTrue(app.images["Received by your computer"].waitForExistence(timeout: 60))
        _ = try computer("reset")
        // The computer no longer knows this phone: the user forgets the
        // assistant on the phone (the chat stays), then scans the new code.
        element("chat.settings").tap()
        // (Settings layout, 2026-11-30) Connection is on Advanced, and
        // "Forget" on Assistants.
        XCTAssertTrue(app.staticTexts["Settings"].waitForExistence(timeout: 15), "Settings did not open")
        element("settings.row.advanced").tap()
        let connection = element("settings.row.connection")
        for _ in 0..<6 where !(connection.exists && connection.isHittable) { app.swipeUp() }
        XCTAssertTrue(connection.waitForExistence(timeout: 15), "Advanced has no Connection row")
        connection.tap()
        // (QA-fix round, QF8) one relay: the words under it do not promise
        // that another one covers for it.
        XCTAssertTrue(app.staticTexts["The relay passes encrypted messages between this phone and your computer. While it is down, messages wait here until it is back."]
            .waitForExistence(timeout: 15), "the words under a single relay are not the single relay's")
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Several are used at once")).firstMatch.exists,
                       "a single relay is said to be one of several")
        shot("36-live-connection")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(element("settings.row.connection").waitForExistence(timeout: 15), "back from Connection, Advanced is not there")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let assistants = element("settings.row.assistants")
        XCTAssertTrue(assistants.waitForExistence(timeout: 15), "Settings have no Assistants row")
        assistants.tap()
        // One scan per computer: another computer can be added while this one is connected.
        XCTAssertTrue(element("assistants.pair").waitForExistence(timeout: 15), "a connected phone cannot add a computer")
        let forget = element("connection.forget")
        XCTAssertTrue(forget.waitForExistence(timeout: 15))
        forget.tap()
        let confirm = app.buttons["Forget"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 15))
        shot("37-live-forget-question")
        confirm.tap()
        XCTAssertTrue(element("chat.scan").waitForExistence(timeout: 60), "after \"forget\" the chat is not shown as no longer connected")
        XCTAssertTrue(app.staticTexts["Before the reset"].exists, "\"forget\" took the chat")
        element("chat.scan").tap()
        let last = try computer("pair")
        XCTAssertNotEqual(
            last.components(separatedBy: "&").first { $0.hasPrefix("a=") }, first.components(separatedBy: "&").first { $0.hasPrefix("a=") },
            "after a reset the computer has the same identity")
        enterCode(last)
        XCTAssertTrue(element("paired.start").waitForExistence(timeout: 90), "the phone was not paired with the new identity")
        element("paired.start").tap()
        XCTAssertTrue(element("composer.text").waitForExistence(timeout: 30))
        XCTAssertFalse(app.staticTexts["Before the reset"].exists, "the chat of another identity is shown with the new one")
        send("After the reset")
        shot("38-live-new-identity")
        // Both are in the list of assistants: the connected one, and the
        // one the phone keeps a chat of.
        element("chat.title").tap()
        XCTAssertTrue(app.staticTexts["No longer connected"].waitForExistence(timeout: 15), "the kept chat is not in the list of assistants")
        shot("39-live-assistants")
        scene("6 reset on the computer, forgotten on the phone: the new identity starts an empty chat")

        // 7. The answer to a pairing request never reaches the phone.
        // Back to the chat of the new identity; removed plainly: it stays.
        // (The list of assistants is still up: its connected entry is
        // chosen, which closes the list.)
        let entries = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Bree' AND NOT (label CONTAINS 'No longer connected')"))
            .allElementsBoundByIndex
        (entries.last { $0.isHittable } ?? entries.last)?.tap()
        XCTAssertTrue(element("composer.text").waitForExistence(timeout: 30), "the chat of the new identity did not come back")
        _ = try computer("remove")
        XCTAssertTrue(element("chat.scan").waitForExistence(timeout: 90), "the phone did not learn that it was removed")
        XCTAssertTrue(app.staticTexts["After the reset"].exists)
        // A new code; then the assistant is held still, so that the
        // request waits at the relay and nothing answers it.
        let lost = try computer("pair")
        let before = Int(try computer("stored")) ?? -1
        XCTAssertGreaterThanOrEqual(before, 0, "the relay did not say what it stores")
        _ = try computer("freeze")
        element("chat.scan").tap()
        enterCode(lost)
        XCTAssertTrue(element("pairing.waiting").waitForExistence(timeout: 30), "the app does not say that it is connecting")
        shot("47-live-connecting")
        // The request is at the relay (one more stored event), unanswered.
        var stored = before
        for _ in 0..<50 where stored <= before {
            Thread.sleep(forTimeInterval: 0.3)
            stored = Int(try computer("stored")) ?? before
        }
        XCTAssertGreaterThan(stored, before, "the request to be paired did not reach the relay")
        // The app is ended while it says "connecting…".
        app.terminate()
        _ = try computer("thaw")
        // The assistant takes the request: the computer lists the phone.
        var taken = ""
        for _ in 0..<60 where taken.range(of: "[0-9a-f]{8}", options: .regularExpression) == nil {
            Thread.sleep(forTimeInterval: 1)
            taken = try computer("list")
        }
        XCTAssertTrue(taken.range(of: "[0-9a-f]{8}", options: .regularExpression) != nil, "the computer did not take the request of the phone that was ended: \(taken)")
        _ = try computer("remove-erase")
        // The app again: not paired, and it asks for nothing. The farewell
        // that waited at the relay reaches it, and the chat it kept of the
        // earlier pairing with that assistant is erased.
        app.launch()
        gone(app.staticTexts["After the reset"], "\"remove and erase\" did not reach the chat kept of an earlier pairing after the app was ended with its request unanswered", timeout: 120)
        XCTAssertFalse(element("composer.text").exists, "the app that was ended while connecting is paired")
        // The other identity's chat is untouched (it is the one shown now).
        XCTAssertTrue(app.staticTexts["Before the reset"].waitForExistence(timeout: 30), "the chat of another identity went with it")
        shot("48-live-erased-after-restart")
        scene("7 the answer to a pairing request never reached the phone (the app was ended while connecting): remove and erase on the computer erased the chat kept of the earlier pairing; the other identity's chat stays")
    }
}
