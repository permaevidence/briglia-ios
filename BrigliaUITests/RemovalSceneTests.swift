import XCTest

/// The computer removes a phone that is still asking to be paired, as the
/// user sees it: the real app in the simulator against the test peer
/// (`tools/removal-scene.sh` starts the peer and does on the computer what
/// this test asks for, through files: `<n>.request` holds one word, the
/// answer is written to `<n>.answer`).
///
/// The computer takes a request to be paired before the phone has the
/// answer. Here that answer is lost (the peer's relay accepts it and
/// throws it away), and the phone is then removed on the computer. The
/// screen that says "Connecting…" must leave it and say, in plain words,
/// that this phone was removed on the computer: not that the computer did
/// not answer, and not nothing.
///
/// Tests 3 and 4 (the tests of a class run in the order of their names):
/// what the app says when "Forget" and "Delete this chat" could not be
/// done. The app is started with `-labFault chat` (debug builds only: a
/// chat store that cannot write down the end of a pairing or a request to
/// delete). Each is said in an alert, whatever screen is up, and the phone
/// stays paired with its chat.
///
/// Tests 5 to 8 (correction round 2): what the app says when it is **not
/// known** whether "Delete this chat" was saved, or whether "Forget" took
/// effect. `-labFault chat-unknown`: a request to delete is written, its
/// write reports a failure, and the list of requests cannot be read for a
/// while. `-labFault link-unknown`: the save that ends a pairing is
/// written, reports a failure, and the link's file cannot be read for a
/// while. Neither sentence says "it was not done": that is not known.
final class RemovalSceneTests: XCTestCase {
    private var steps: URL!
    private var shots: URL?
    /// The requests are numbered through both tests of a run.
    private static var step = 0
    private let app = XCUIApplication()

    private func computer(_ word: String, timeout: TimeInterval = 60) throws -> String {
        RemovalSceneTests.step += 1
        let step = RemovalSceneTests.step
        try Data(word.utf8).write(to: steps.appendingPathComponent("\(step).request"), options: .atomic)
        let answer = steps.appendingPathComponent("\(step).answer")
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

    private func enterCode(_ code: String) {
        let field = element("pairing.code")
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the pairing screen does not offer the code as text")
        field.tap()
        field.typeText(code)
        element("pairing.connect").tap()
    }

    private func launch(language: String, fault: Bool = false, faultName: String = "chat") throws {
        guard let folder = ProcessInfo.processInfo.environment["BRIGLIA_SCENE_STEPS"] else {
            throw XCTSkip("the peer is not running: run this through tools/removal-scene.sh")
        }
        steps = URL(fileURLWithPath: folder)
        shots = ProcessInfo.processInfo.environment["BRIGLIA_SCENE_SHOTS"].map { URL(fileURLWithPath: $0) }
        continueAfterFailure = false
        app.launchArguments = ["-link", "live", "-AppleLanguages", "(\(language))", "-AppleLocale", language == "it" ? "it_IT" : "en_US"]
        LiveLaunch.guarded(app)
        if fault { app.launchArguments += ["-labFault", faultName] }
        app.launch()
    }

    private func removedWhileConnecting(language: String, says sentence: String, connecting: String, shotName: String) throws {
        try launch(language: language)

        XCTAssertTrue(element("welcome.scan").waitForExistence(timeout: 60), "a phone that is not paired does not show the welcome screen")
        XCTAssertFalse(element("welcome.removed").exists, "the welcome screen speaks of a removal before there was one")
        element("welcome.scan").tap()
        // A peer that knows no phone, its assistant off, and its code.
        _ = try computer("fresh")
        let code = try computer("offer")
        XCTAssertTrue(code.hasPrefix("briglia://pair?"), "the peer gave no pairing code: \(code)")
        let before = Int(try computer("stored")) ?? -1
        enterCode(code)
        let waiting = element("pairing.waiting")
        XCTAssertTrue(waiting.waitForExistence(timeout: 30), "the app does not say that it is connecting")
        XCTAssertEqual(waiting.label, connecting)
        XCTAssertFalse(element("pairing.removed").exists)
        // The request is at the relay, and nobody answers it. The phone
        // asks again five seconds after its first request; this waits for
        // that repeat, so that the next one (fifteen seconds later) is far
        // from what follows: a repeat that reached a computer that has the
        // phone would be answered again, and that answer would pair it.
        var stored = before
        for _ in 0..<60 where stored < before + 2 {
            Thread.sleep(forTimeInterval: 0.3)
            stored = Int(try computer("stored")) ?? before
        }
        XCTAssertEqual(stored, before + 2, "the request to be paired and its first repeat did not reach the relay")

        // The computer comes on and takes the request; its answer is lost;
        // the phone is removed there.
        _ = try computer("take-lose-remove")
        let removed = element("pairing.removed")
        XCTAssertTrue(removed.waitForExistence(timeout: 60), "the app does not say that the phone was removed while it was connecting")
        XCTAssertEqual(removed.label, sentence)
        XCTAssertFalse(waiting.exists, "the app still says that it is connecting")
        XCTAssertFalse(element("pairing.unanswered").exists, "the app says that the computer did not answer")
        XCTAssertFalse(element("pairing.problem").exists)
        XCTAssertTrue(element("pairing.code").exists, "after the removal no other code can be given")
        shot(shotName)

        // The screen is closed: it was seen there, and the welcome screen
        // does not say it again. The phone is not paired.
        element("pairing.close").tap()
        XCTAssertTrue(element("welcome.scan").waitForExistence(timeout: 30), "after the removal the app does not start over")
        XCTAssertFalse(element("welcome.removed").exists, "what was seen on the pairing screen is said again on the welcome screen")
        print("SCENE removed while connecting (\(language)): the app left \"connecting…\" and said so")
    }

    /// Opens Settings › Assistants (where "Forget" and "Delete this chat"
    /// are since the settings layout, 2026-11-30) from the chat of a
    /// connected assistant. The row is found by its identifier; `title` is
    /// its words in the language of the run, which must be shown too.
    private func openAssistants(_ title: String) {
        element("chat.settings").tap()
        let row = element("settings.row.assistants")
        XCTAssertTrue(app.navigationBars.firstMatch.waitForExistence(timeout: 15), "Settings did not open")
        for _ in 0..<6 where !(row.exists && row.isHittable) { app.swipeUp() }
        XCTAssertTrue(row.waitForExistence(timeout: 15), "Settings have no Assistants row")
        XCTAssertTrue(app.staticTexts[title].firstMatch.exists, "the Assistants row does not say \(title)")
        row.tap()
    }

    /// The alert that is up says `sentence`; it is closed by its button.
    private func alertSays(_ sentence: String, shotName: String, _ what: String) {
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 30), what)
        // (Matched by a predicate: XCUITest refuses an identifier longer
        // than 128 characters, and the sentences of tests 5 and 6 are.)
        let said = alert.staticTexts.matching(NSPredicate(format: "label == %@", sentence)).firstMatch
        XCTAssertTrue(said.exists || alert.label == sentence, "the alert does not say it in these words: \(alert.label)")
        shot(shotName)
        alert.buttons["OK"].tap()
        let closed = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: alert)
        XCTAssertEqual(XCTWaiter().wait(for: [closed], timeout: 15), .completed, "the alert stays")
    }

    private func whatCouldNotBeDoneIsSaid(
        language: String, pairs: Bool, assistants: String, forget: String, delete: String, notForgotten: String, notDeleted: String,
        shotNames: (String, String)
    ) throws {
        try launch(language: language, fault: true)
        if pairs {
            XCTAssertTrue(element("welcome.scan").waitForExistence(timeout: 60), "a phone that is not paired does not show the welcome screen")
            element("welcome.scan").tap()
            _ = try computer("fresh")
            enterCode(try computer("code"))
            XCTAssertTrue(element("paired.start").waitForExistence(timeout: 90), "the phone was not paired")
            element("paired.start").tap()
        }
        XCTAssertTrue(element("composer.text").waitForExistence(timeout: 60), "the phone is not paired")

        // "Forget": the end of the pairing cannot be written to the chat,
        // so the pairing stands, and the app says so.
        openAssistants(assistants)
        let forgetRow = element("connection.forget")
        XCTAssertTrue(forgetRow.waitForExistence(timeout: 15))
        forgetRow.tap()
        let confirmForget = app.buttons[forget]
        XCTAssertTrue(confirmForget.waitForExistence(timeout: 15))
        confirmForget.tap()
        alertSays(notForgotten, shotName: shotNames.0, "a \"forget\" that was not done is not said")
        XCTAssertTrue(element("composer.text").waitForExistence(timeout: 30), "after a \"forget\" that was not done the phone is not paired")
        XCTAssertFalse(element("chat.scan").exists)

        // "Delete this chat": the request cannot be written down, so
        // nothing is deleted, and the app says so.
        openAssistants(assistants)
        let deleteRow = element("connection.delete")
        for _ in 0..<4 where !(deleteRow.exists && deleteRow.isHittable) { app.swipeUp() }
        XCTAssertTrue(deleteRow.waitForExistence(timeout: 15), "Assistants does not offer to delete the chat")
        deleteRow.tap()
        let confirmDelete = app.buttons[delete]
        XCTAssertTrue(confirmDelete.waitForExistence(timeout: 15))
        confirmDelete.tap()
        alertSays(notDeleted, shotName: shotNames.1, "a \"delete this chat\" that was not done is not said")
        XCTAssertTrue(element("composer.text").waitForExistence(timeout: 30), "after a deletion that was not done the phone is not paired")
        print("SCENE what could not be done is said (\(language)): forget, delete this chat; the phone is still paired")
    }

    /// "Delete this chat" of which it is not known whether it was saved:
    /// said as that. (The phone is paired: tests 3 and 4 left it so.)
    private func deletionThatIsNotKnownIsSaid(language: String, assistants: String, delete: String, sentence: String, shotName: String) throws {
        try launch(language: language, fault: true, faultName: "chat-unknown")
        XCTAssertTrue(element("composer.text").waitForExistence(timeout: 60), "the phone is not paired")
        openAssistants(assistants)
        let deleteRow = element("connection.delete")
        for _ in 0..<4 where !(deleteRow.exists && deleteRow.isHittable) { app.swipeUp() }
        XCTAssertTrue(deleteRow.waitForExistence(timeout: 15), "Assistants does not offer to delete the chat")
        deleteRow.tap()
        let confirmDelete = app.buttons[delete]
        XCTAssertTrue(confirmDelete.waitForExistence(timeout: 15))
        confirmDelete.tap()
        alertSays(sentence, shotName: shotName, "a \"delete this chat\" of which nothing is known is not said")
        print("SCENE what is not known is said (\(language)): delete this chat")
    }

    /// "Forget" of which it is not known what became: said as that, and
    /// not said any more when the phone knows again (the pairing ended:
    /// the chat is kept, "no longer connected").
    private func forgetThatIsNotKnownIsSaid(language: String, pairs: Bool, assistants: String, forget: String, sentence: String, shotName: String) throws {
        try launch(language: language, fault: true, faultName: "link-unknown")
        if pairs {
            // The chat the phone keeps of the assistant it was connected
            // to: a new code of the same computer.
            XCTAssertTrue(element("chat.scan").waitForExistence(timeout: 60), "the phone does not show the chat it keeps")
            element("chat.scan").tap()
            enterCode(try computer("code"))
            XCTAssertTrue(element("paired.start").waitForExistence(timeout: 90), "the phone was not paired")
            element("paired.start").tap()
        }
        XCTAssertTrue(element("composer.text").waitForExistence(timeout: 60), "the phone is not paired")
        openAssistants(assistants)
        let forgetRow = element("connection.forget")
        XCTAssertTrue(forgetRow.waitForExistence(timeout: 15))
        forgetRow.tap()
        let confirmForget = app.buttons[forget]
        XCTAssertTrue(confirmForget.waitForExistence(timeout: 15))
        confirmForget.tap()
        alertSays(sentence, shotName: shotName, "a \"forget\" of which nothing is known is not said")
        // The phone knows again: the pairing had ended; the chat is kept.
        XCTAssertTrue(element("chat.scan").waitForExistence(timeout: 90), "after the forget took effect the chat is not shown as no longer connected")
        XCTAssertFalse(app.alerts.firstMatch.exists, "something is still said about a forget that took effect")
        print("SCENE what is not known is said (\(language)): forget; it took effect, the chat is kept")
    }

    func test1RemovedWhileConnectingIsSaidInEnglish() throws {
        try removedWhileConnecting(
            language: "en",
            says: "This phone was removed on your computer while it was connecting. To connect it again, show a new code on your computer.",
            connecting: "Connecting to Bree…", shotName: "49-live-removed-while-connecting")
    }

    func test2RemovedWhileConnectingIsSaidInItalian() throws {
        try removedWhileConnecting(
            language: "it",
            says: "Questo telefono è stato rimosso sul computer mentre si stava collegando. Per collegarlo di nuovo, mostra un nuovo codice sul computer.",
            connecting: "Collegamento a Bree in corso…", shotName: "50-it-removed-while-connecting")
    }

    func test3ForgetAndDeleteThatCouldNotBeDoneAreSaidInEnglish() throws {
        try whatCouldNotBeDoneIsSaid(
            language: "en", pairs: true, assistants: "Assistants", forget: "Forget", delete: "Delete",
            notForgotten: "This phone is still connected to Bree. It could not be forgotten just now. Try again in a moment.",
            notDeleted: "The chat with Bree was not deleted. This phone could not save the request. Try again in a moment.",
            shotNames: ("51-live-not-forgotten", "52-live-not-deleted"))
    }

    func test4ForgetAndDeleteThatCouldNotBeDoneAreSaidInItalian() throws {
        // The same phone, still paired (nothing was forgotten or deleted).
        try whatCouldNotBeDoneIsSaid(
            language: "it", pairs: false, assistants: "Assistenti", forget: "Dimentica", delete: "Elimina",
            notForgotten: "Questo telefono è ancora collegato a Bree. Non è stato possibile dimenticarlo in questo momento. Riprova tra poco.",
            notDeleted: "La chat con Bree non è stata eliminata. Questo telefono non ha potuto salvare la richiesta. Riprova tra poco.",
            shotNames: ("53-it-not-forgotten", "54-it-not-deleted"))
    }

    func test5DeletionThatIsNotKnownIsSaidInEnglish() throws {
        try deletionThatIsNotKnownIsSaid(
            language: "en", assistants: "Assistants", delete: "Delete",
            sentence: "This phone could not tell whether the request to delete the chat with Bree was saved. If the chat is still here in a moment, delete it again.",
            shotName: "55-live-delete-not-known")
    }

    func test6DeletionThatIsNotKnownIsSaidInItalian() throws {
        try deletionThatIsNotKnownIsSaid(
            language: "it", assistants: "Assistenti", delete: "Elimina",
            sentence: "Questo telefono non è riuscito a capire se la richiesta di eliminare la chat con Bree è stata salvata. Se tra poco la chat è ancora qui, eliminala di nuovo.",
            shotName: "56-it-delete-not-known")
    }

    func test7ForgetThatIsNotKnownIsSaidInEnglish() throws {
        try forgetThatIsNotKnownIsSaid(
            language: "en", pairs: false, assistants: "Assistants", forget: "Forget",
            sentence: "This phone could not tell whether Bree was forgotten. If it is still here in a moment, forget it again.",
            shotName: "57-live-forget-not-known")
    }

    func test8ForgetThatIsNotKnownIsSaidInItalian() throws {
        try forgetThatIsNotKnownIsSaid(
            language: "it", pairs: true, assistants: "Assistenti", forget: "Dimentica",
            sentence: "Questo telefono non è riuscito a capire se Bree è stato dimenticato. Se tra poco è ancora qui, dimenticalo di nuovo.",
            shotName: "58-it-forget-not-known")
    }
}
