import XCTest

/// (Build 5, owner requests of 2026-12-06) the real app in the simulator
/// against the real Briglia CLI in the private laboratory
/// (`BRIGLIA_LAB_SCENES=b5 tools/lab-scenes.sh`):
///
/// 1. B5-L1, the microphone with files: a photo in the tray, the microphone is
///    still there beside Send; a voice note recorded then goes with the photo
///    and the typed text (the computer keeps the photo with the text, then takes
///    the voice note), and the composer is empty.
/// 2. B5-L2, "Add to Briglia": the laboratory stages a photo and a link in the
///    App Group's container as the share extension does (and one entry with a
///    token that is not the current one); Briglia, behind, is opened again by
///    the user (the extension does not open it): the photo is in
///    the tray, the link in the composer's text, the stale entry is not,
///    nothing was sent, and the staged entries are gone.
/// 4. B5-L4, a voice note sent as the app goes behind, while it is still being
///    encoded (4 s in the laboratory): it is handed to the link while the app
///    is behind (the extra time waits for it), and the computer received and
///    answered it then: the phone's chat store, read while the app is still
///    behind, holds one more voice note with the computer's answer (in the
///    laboratory "refused", code "transcription": it has no transcription key).
/// 3. B5-L3, the quiet return: the app goes behind for a few seconds (its
///    extra time keeps the connection) and then for longer than its extra time
///    (the connection is closed cleanly); at each return "Connecting…" is never
///    shown in the first two seconds, and a text sent right after the return
///    reaches the computer.
final class BuildFiveSceneTests: XCTestCase {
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

    private func computer(_ word: String, until condition: (String) -> Bool, timeout: TimeInterval = 120) throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        var last = ""
        while Date() < deadline {
            last = try computer(word)
            if condition(last) { return last }
            Thread.sleep(forTimeInterval: 2)
        }
        return last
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
        guard let folder = ProcessInfo.processInfo.environment["BRIGLIA_LAB_STEPS"],
              let files = ProcessInfo.processInfo.environment["BRIGLIA_LAB_FILES"] else {
            throw XCTSkip("the laboratory is not running: run this through BRIGLIA_LAB_SCENES=b5 tools/lab-scenes.sh")
        }
        steps = URL(fileURLWithPath: folder)
        let taken = (try? FileManager.default.contentsOfDirectory(atPath: folder))?.filter { $0.hasSuffix(".request") }.count ?? 0
        step = taken
        shots = ProcessInfo.processInfo.environment["BRIGLIA_LAB_SHOTS"].map { URL(fileURLWithPath: $0) }
        continueAfterFailure = false
        app.launchArguments = ["-link", "live", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-labPickMedia", files + "/lab-large.jpg", "-labVoiceFile", files + "/lab-speech.wav",
                               // (B5-L4) the voice note's encoding takes 4 s more.
                               "-labVoiceDelay", "4"]
        LiveLaunch.guarded(app)
        if let control = ProcessInfo.processInfo.environment["BRIGLIA_LAB_LOG_CONTROL"] {
            app.launchArguments += ["-labLogControl", control]
        }
        app.launch()
    }

    private func pair() throws {
        XCTAssertTrue(element("welcome.scan").waitForExistence(timeout: 60), "a phone that was never paired does not show the welcome screen")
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
    }

    private func pickPhoto() {
        for _ in 0..<3 {
            XCTAssertTrue(element("composer.attach").waitForExistence(timeout: 30), "there is no + button")
            element("composer.attach").tap()
            let item = app.buttons["Photo library"].firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: 10), "the + menu has no Photo library")
            Thread.sleep(forTimeInterval: 0.8)
            item.tap()
            Thread.sleep(forTimeInterval: 1)
            if element("composer.file").waitForExistence(timeout: 30) { return }
            for word in ["Cancel", "Close"] where app.buttons[word].firstMatch.exists {
                app.buttons[word].firstMatch.tap()
                break
            }
        }
        XCTFail("the photo did not reach the tray")
    }

    /// "Connecting…" is never on the screen for `seconds` (looked at every
    /// tenth of a second).
    private func neverConnecting(for seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if app.staticTexts["Connecting…"].exists { return false }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return true
    }

    func test1BuildFiveAgainstTheRealAssistant() throws {
        try launch()
        try pair()

        // 1. A voice note with a photo and a text.
        pickPhoto()
        XCTAssertTrue(element("composer.mic").waitForExistence(timeout: 10), "the microphone went when a file was in the composer")
        XCTAssertTrue(app.buttons["Send"].exists, "Send is not beside the microphone")
        let composer = element("composer.text")
        composer.tap()
        composer.typeText("Photo with a voice note")
        shot("90-b5-mic-beside-send")
        element("composer.mic").tap()
        let sendVoice = app.buttons["Send the voice note"]
        XCTAssertTrue(sendVoice.waitForExistence(timeout: 10), "recording did not begin")
        Thread.sleep(forTimeInterval: 1.5)
        sendVoice.tap()
        XCTAssertTrue(app.staticTexts["Photo with a voice note"].waitForExistence(timeout: 30), "the caption is not in the chat")
        XCTAssertTrue(element("voice.bubble").waitForExistence(timeout: 60), "the voice note is not in the chat")
        XCTAssertFalse(element("composer.file").exists, "the photo stayed in the composer")
        let line = try computer("media", until: { $0.contains("Photo with a voice note") })
        XCTAssertTrue(line.contains("Photo with a voice note") && line.contains("image"), "the computer did not keep the photo with its text: \(line)")
        let note = try computer("voice-note")
        XCTAssertTrue(note.hasPrefix("ogg-opus"), "the voice note was not sent: \(note)")
        shot("91-b5-sent-together")
        scene("B5-L1 a photo + text + voice note in one send; the computer keeps the photo with the text and took the voice note: \(note)")

        // 2. "Add to Briglia", the extension's part played by the laboratory.
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(try computer("stage lab-full.jpg.old").hasPrefix("staged"))
        XCTAssertTrue(try computer("stage lab-large.jpg").hasPrefix("staged"))
        // While the app is behind, the shared photo waits. The entry with an
        // old token may go at once: the app clears those away whenever it
        // looks at its chats, also behind.
        XCTAssertEqual(try computer("staged-current"), "1", "the shared photo did not wait for the app to come to the front")
        // The extension does not open Briglia: the user does.
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20), "Briglia did not come to the front")
        XCTAssertTrue(element("composer.file").waitForExistence(timeout: 60), "the shared photo is not in the tray")
        let text = element("composer.text")
        XCTAssertTrue((text.value as? String ?? "").contains("https://example.com/shared"), "the shared link is not in the composer: \(text.value ?? "")")
        XCTAssertFalse((text.value as? String ?? "").contains("stale"), "the entry with an old token reached the composer")
        // (A chip's identifier reaches its children: counted by its Remove button.)
        XCTAssertTrue(app.buttons["Remove lab-large.jpg"].exists, "the shared photo's chip is not in the tray")
        XCTAssertFalse(app.buttons["Remove lab-full.jpg"].exists, "the photo staged with an old token is in the tray")
        XCTAssertEqual(try computer("staged-count"), "0", "an entry was left in the App Group")
        XCTAssertFalse(app.staticTexts["https://example.com/shared"].exists, "the link was sent")
        shot("92-b5-shared-in-tray")
        scene("B5-L2 a staged photo and link are in the composer when Briglia is opened again; the stale entry was deleted, not taken; nothing sent")
        // Sent by the user, as any composer.
        app.buttons["Send"].tap()
        let shared = try computer("media", until: { $0.contains("https://example.com/shared") })
        let sharedLine = shared.split(separator: "\n").first { $0.contains("https://example.com/shared") }.map(String.init) ?? ""
        XCTAssertTrue(sharedLine.contains("image"), "the shared photo did not go with its text: \(shared)")

        // 3. The quiet return: a short time behind, then a long one.
        for (behind, label) in [(6.0, "short"), (40.0, "long")] {
            XCUIDevice.shared.press(.home)
            Thread.sleep(forTimeInterval: behind)
            app.activate()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
            XCTAssertTrue(neverConnecting(for: 2.0), "\"Connecting…\" was shown at a return after a \(label) time behind")
            let word = "Back after a \(label) time"
            let field = element("composer.text")
            field.tap()
            field.typeText(word)
            app.buttons["Send"].tap()
            let got = try computer("texts", until: { $0.contains(word) }, timeout: 60)
            XCTAssertTrue(got.contains(word), "a text sent right after the return did not reach the computer")
            scene("B5-L3 back after \(Int(behind)) s behind: no \"Connecting…\" in the first 2 s; a text sent at once reached the computer")
        }
        shot("93-b5-after-return")

        // 4. A voice note sent, and the app behind at once, while it is still
        // being encoded (4 s in the laboratory): the extra time behind waits
        // for it, so it is handed to the link while the app is behind (the
        // phone's own chat store, read while the app is behind, holds it, not
        // as a draft). Without the wait, the app is suspended before the note
        // exists at all.
        let rowsBefore = try computer("voice-rows")
        let countBefore = Int(rowsBefore.split(separator: " ").first?.dropFirst("count=".count) ?? "") ?? -1
        XCTAssertTrue(element("composer.mic").waitForExistence(timeout: 10))
        element("composer.mic").tap()
        let send = app.buttons["Send the voice note"]
        XCTAssertTrue(send.waitForExistence(timeout: 10), "recording did not begin")
        Thread.sleep(forTimeInterval: 1.5)
        send.tap()
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 14)
        let rowsBehind = try computer("voice-rows")
        let countBehind = Int(rowsBehind.split(separator: " ").first?.dropFirst("count=".count) ?? "") ?? -1
        XCTAssertGreaterThanOrEqual(countBefore, 0, "the phone's chat was not read: \(rowsBefore)")
        XCTAssertEqual(countBehind, countBefore + 1, "the voice note sent as the app went behind did not reach the link while it was behind: \(rowsBehind)")
        // (The gate, WB5) not only handed to the link: delivered and answered
        // while the app was behind. The laboratory's computer has no
        // transcription key, so its answer to every voice note (L1's too) is
        // "refused" with the code "transcription": that answer is the proof
        // the computer received it.
        XCTAssertTrue(rowsBehind.hasSuffix("newest=refused code=transcription"),
                      "the voice note sent as the app went behind did not reach the computer while it was behind: \(rowsBehind)")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        scene("B5-L4 a voice note sent as the app went behind (encoding 4 s): handed to the link while behind (\(rowsBefore) -> \(rowsBehind))")
    }
}
