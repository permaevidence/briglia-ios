import XCTest

/// (Media slice, 2026-11-30) the real app in the simulator against the real
/// Briglia CLI in the private laboratory, the media scene
/// (`BRIGLIA_LAB_SCENES=media tools/lab-scenes.sh`). The laboratory's photos
/// and videos (`tools/lab/make_media.swift`) stand for the library's choice
/// (`-labPickMedia`, one per tap of "Photo library", in this order):
/// lab-large.jpg, lab-full.jpg, lab-long.mov, lab-clip.mov. The laboratory
/// has no file host: every file goes through the relays (at most 256 KB).
///
/// 1. A large photo goes compressed (the default): the computer keeps a
///    1200×1600 JPEG, upright, with no location and no camera details (ImageIO
///    writes a minimal EXIF of its own: colour space and size).
/// 2. A photo with "Full quality" on: the computer keeps the original, byte
///    for byte (location included).
/// 3. A long video is compressed with its progress in the tray, then
///    cancelled with its ×: nothing reaches the composer.
/// 4. A short video goes compressed: the computer keeps a 720×1280 H.264
///    MP4 with no location (a document: the link has no class for videos).
/// 5. The viewer: a photo full screen (zoom, Share, Save to Photos), a video in
///    the player, the computer's file in Quick Look under its own name; no
///    named copy is left after any of them.
/// 6. The relay stops: the header says "Connecting…" (no banner) for the
///    grace period, then "Computer offline" with the banner; the relay is
///    back: both go.
/// 7. (test2, Italian) the tray with the switch and a video in progress, and
///    the viewer, the voice bubble and the video tiles on the scene's own
///    photos, voice note and short video (build 3: it sends them itself,
///    rather than use whatever the English scene left).
/// 8. A voice note: the
///    laboratory's speech (`say`, `lab-speech.wav`) stands for the microphone
///    and is encoded as the microphone's sound is; the computer gets an Ogg
///    Opus note of at most 150 KB a minute and takes it as a voice note (it
///    answers that it cannot transcribe it: the laboratory has no network and
///    no transcription key); the note plays in its bubble (Pause, elapsed
///    time, a drag of its bar), in English and Italian, light and dark.
/// 9. (Build 3) videos as chat
///    apps show them: the video being compressed has its thumbnail in the
///    tray; the video the computer sends (`lab-received.mov`, 4 s) and the
///    one the phone sent (0.6 s) are tiles with their frame, a play button
///    and their duration ("Video, 0:04", "Video, 0:01"), light and dark, in
///    English and Italian; a tap opens the player.
final class MediaSceneTests: XCTestCase {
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

    private func launch(language: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["BRIGLIA_LAB_STEPS"],
              let files = ProcessInfo.processInfo.environment["BRIGLIA_LAB_FILES"] else {
            throw XCTSkip("the laboratory is not running: run this through BRIGLIA_LAB_SCENES=media tools/lab-scenes.sh")
        }
        steps = URL(fileURLWithPath: folder)
        // Each test asks its own numbered steps (the watcher's numbers go on).
        let taken = (try? FileManager.default.contentsOfDirectory(atPath: folder))?.filter { $0.hasSuffix(".request") }.count ?? 0
        step = taken
        shots = ProcessInfo.processInfo.environment["BRIGLIA_LAB_SHOTS"].map { URL(fileURLWithPath: $0) }
        continueAfterFailure = false
        let media = ["lab-large.jpg", "lab-full.jpg", "lab-long.mov", "lab-clip.mov"].map { files + "/" + $0 }.joined(separator: ",")
        app.launchArguments = ["-link", "live", "-AppleLanguages", "(\(language))", "-AppleLocale", language == "it" ? "it_IT" : "en_US",
                               "-labPickMedia", media, "-labVoiceFile", files + "/lab-speech.wav"]
        LiveLaunch.guarded(app)
        if let control = ProcessInfo.processInfo.environment["BRIGLIA_LAB_LOG_CONTROL"] {
            app.launchArguments += ["-labLogControl", control]
        }
        app.launch()
    }

    /// The + menu's photo library. (Found by the laboratory: a tap made
    /// while the menu was still opening landed on "Choose a file", whose
    /// system picker then covered the chat; the item is tapped only once it
    /// is still, and a picker opened by mistake is closed and the pick tried
    /// again.)
    private func pickMedia(_ menuWord: String = "Photo library") {
        for _ in 0..<3 {
            XCTAssertTrue(element("composer.attach").waitForExistence(timeout: 30), "there is no + button")
            element("composer.attach").tap()
            let item = app.buttons[menuWord].firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: 10), "the + menu has no \(menuWord)")
            Thread.sleep(forTimeInterval: 0.8)
            item.tap()
            Thread.sleep(forTimeInterval: 1)
            let wrongPicker = app.navigationBars["Recents"].exists || app.staticTexts["No Recents"].exists
                || app.staticTexts["Nessun elemento recente"].exists
            if !wrongPicker { return }
            for word in ["Cancel", "Annulla", "Close", "Chiudi"] where app.buttons[word].firstMatch.exists {
                app.buttons[word].firstMatch.tap()
                break
            }
            Thread.sleep(forTimeInterval: 1)
        }
        XCTFail("the photo library could not be chosen from the + menu")
    }

    private func sendWithCaption(_ caption: String) {
        let composer = element("composer.text")
        composer.tap()
        composer.typeText(caption)
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts[caption].waitForExistence(timeout: 30), "the caption is not in the chat")
    }

    /// The computer's line for the message with this caption (`media` step).
    private func stored(_ caption: String) throws -> String {
        let all = try computer("media", until: { $0.contains(caption) })
        let line = all.split(separator: "\n").first { $0.contains(caption) }.map(String.init) ?? ""
        XCTAssertFalse(line.isEmpty, "the computer has no message \"\(caption)\" with a file: \(all)")
        return line
    }

    func test1MediaAgainstTheRealAssistant() throws {
        try launch(language: "en")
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

        // 1. A large photo, compressed.
        pickMedia()
        XCTAssertTrue(element("composer.file").waitForExistence(timeout: 30), "the large photo is not in the composer")
        XCTAssertTrue(element("composer.fullQuality").waitForExistence(timeout: 5), "the switch is not offered for a photo with an original")
        shot("70-media-tray-photo")
        sendWithCaption("Compressed photo")
        let first = try stored("Compressed photo")
        XCTAssertTrue(first.contains("image") && first.contains("jpeg=1200x1600") && first.contains("gps=no") && first.contains("camera=no"),
                      "the computer did not keep a 1200x1600 JPEG without location or camera details: \(first)")
        scene("M1 a 4032x3024 photo (EXIF orientation 6, location) left compressed; the computer keeps: \(first)")

        // 2. "Full quality": the original.
        pickMedia()
        XCTAssertTrue(element("composer.fullQuality").waitForExistence(timeout: 30), "the switch is not offered")
        let toggle = element("composer.fullQuality").switches.firstMatch
        (toggle.exists ? toggle : element("composer.fullQuality")).tap()
        XCTAssertTrue(app.staticTexts["Originals, larger, with their details such as location."].waitForExistence(timeout: 5),
                      "the switch did not turn on")
        shot("71-media-tray-full-quality")
        sendWithCaption("Full quality photo")
        let second = try stored("Full quality photo")
        let fixture = try computer("fixture lab-full.jpg")
        XCTAssertTrue(second.contains("sha256=\(fixture)"), "the computer did not keep the original byte for byte: \(second) vs \(fixture)")
        XCTAssertTrue(second.contains("gps=yes"), "the original lost its location: \(second)")
        XCTAssertFalse(element("composer.fullQuality").exists, "the switch outlived its message")
        scene("M2 \"Full quality\": the computer keeps the original byte for byte (sha256 \(fixture.prefix(12))…, location kept): \(second)")

        // 3. A long video in progress, cancelled.
        pickMedia()
        let preparing = element("composer.preparing")
        let shown = preparing.waitForExistence(timeout: 30)
        if !shown {
            shot("72-debug")
            if let shots { try? app.debugDescription.write(to: shots.appendingPathComponent("72-debug.png.txt"), atomically: true, encoding: .utf8) }
        }
        XCTAssertTrue(shown, "the video being compressed is not shown")
        let compressing = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Compressing…")).firstMatch
        XCTAssertTrue(compressing.waitForExistence(timeout: 60), "no progress is shown for the video")
        shot("72-media-video-in-progress")
        // (Build 3) the video being compressed shows its thumbnail in the tray:
        // an image labelled "Video" in the chip (the chip's own identifier,
        // composer.preparing, is the one SwiftUI reports for what is inside it),
        // 34 points wide (the system reports it about 34 by 60, its play mark
        // separately, about 7 by 8), seen WHILE the video is still being
        // compressed. Both conditions are needed (the recorded frames showed
        // why): the system's "video" symbol shown when there is no thumbnail is
        // labelled "Video" too, about 21 by 14; and once the compression ends
        // the ready file's chip shows its thumbnail anyway, so a check that
        // waits long enough passes without the tray's thumbnail (the planted
        // bug WU13 escaped a check by label alone, then one by size alone).
        // Every candidate's frame is written beside the screenshots.
        let videoImages = app.images.matching(NSPredicate(format: "label == %@", "Video"))
        var frames: [String] = []
        func thumbnailOnScreen() -> Bool {
            let all = videoImages.allElementsBoundByIndex.filter { $0.exists }
            let stillCompressing = compressing.exists
            frames.append("compressing=\(stillCompressing) " + all.map { "\($0.frame)" }.joined(separator: " ; "))
            return stillCompressing && all.contains { (30...40).contains($0.frame.width) && $0.frame.height >= 30 }
        }
        var thumbnailShown = thumbnailOnScreen()
        let thumbnailDeadline = Date().addingTimeInterval(15)
        while !thumbnailShown && Date() < thumbnailDeadline {
            Thread.sleep(forTimeInterval: 0.5)
            thumbnailShown = thumbnailOnScreen()
        }
        if let shots { try? frames.joined(separator: "\n").write(to: shots.appendingPathComponent("72-thumbnail-frames.png.txt"), atomically: true, encoding: .utf8) }
        if !thumbnailShown, let shots { try? app.debugDescription.write(to: shots.appendingPathComponent("72-thumbnail-debug.png.txt"), atomically: true, encoding: .utf8) }
        XCTAssertTrue(thumbnailShown, "no thumbnail for the video being compressed")
        XCTAssertFalse(app.buttons["Send"].isEnabled, "Send is offered while a video is being prepared")
        app.buttons["Cancel lab-long.mov"].tap()
        XCTAssertTrue(preparing.waitForNonExistence(timeout: 10), "the cancelled video is still shown")
        Thread.sleep(forTimeInterval: 2)
        XCTAssertFalse(element("composer.file").exists, "a cancelled video reached the composer")
        scene("M3 a 30 s video was shown compressing with its progress, then cancelled with its x: nothing reached the composer")

        // 4. A short video, compressed.
        pickMedia()
        XCTAssertTrue(element("composer.file").waitForExistence(timeout: 60), "the short video is not in the composer")
        sendWithCaption("Short video")
        let third = try stored("Short video")
        XCTAssertTrue(third.contains("document") && third.contains("mp4=720x1280") && third.contains("codec=avc1") && third.contains("location=no"),
                      "the computer did not keep a 720x1280 H.264 MP4 without location: \(third)")
        scene("M4 a portrait 1920x1080 video (location in its metadata) left compressed; the computer keeps it as a document: \(third)")

        // 5. (The owner's request of 2026-11-30 01:44) the viewer.
        try viewerScene()

        // 6. The relay stops, then comes back.
        _ = try computer("stop-relay")
        let connecting = app.staticTexts["Connecting…"].firstMatch
        XCTAssertTrue(connecting.waitForExistence(timeout: 15), "the dropped link did not show \"Connecting…\"")
        let banner = app.staticTexts["Your computer can't be reached. Messages wait here and are sent when it's back."]
        XCTAssertFalse(banner.exists, "the banner showed within the grace period")
        shot("73-grace-connecting")
        XCTAssertTrue(app.staticTexts["Computer offline"].firstMatch.waitForExistence(timeout: 20), "the link still down after the grace is not offline")
        XCTAssertTrue(banner.exists, "no banner after the grace period")
        shot("74-grace-offline")
        _ = try computer("start-relay")
        XCTAssertTrue(banner.waitForNonExistence(timeout: 60), "the banner stayed after the relay came back")
        XCTAssertFalse(app.staticTexts["Computer offline"].firstMatch.exists)
        XCTAssertFalse(connecting.exists, "a stale \"Connecting…\" after the relay came back")
        scene("M5 the relay stopped: \"Connecting…\" and no banner, then \"Computer offline\" and the banner after the grace; the relay back: both gone")
    }

    private func send(_ text: String) {
        let composer = element("composer.text")
        XCTAssertTrue(composer.waitForExistence(timeout: 60), "there is no composer")
        composer.tap()
        composer.typeText(text)
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 30), "the sent text is not in the chat")
    }

    /// Scrolls the chat until `row` is entirely above the composer, the
    /// attachment tray (found by the laboratory: the Italian part leaves a
    /// photo in the tray, which covered the voice note's Play) and the
    /// keyboard, when they are up.
    private func reveal(_ row: XCUIElement) {
        let composer = element("composer.attach")
        for _ in 0..<8 {
            var floor = composer.exists ? composer.frame.minY - 8 : app.frame.maxY
            for tray in ["composer.file", "composer.preparing", "composer.fullQuality"] {
                let part = element(tray)
                if part.exists { floor = min(floor, part.frame.minY - 8) }
            }
            let top = app.scrollViews.firstMatch.frame.minY
            if row.frame.minY >= top, row.frame.maxY <= floor { return }
            // A short drag in the free part of the chat (never on the keyboard).
            let high = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
            let low = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42))
            if row.frame.maxY > floor { low.press(forDuration: 0.05, thenDragTo: high) } else { high.press(forDuration: 0.05, thenDragTo: low) }
        }
    }

    /// Allows the system's question about adding to Photos, if it is asked.
    private func allowPhotosIfAsked() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for word in ["Allow", "Consenti", "Allow Access", "Allow Full Access"] {
            let button = springboard.buttons[word]
            if button.waitForExistence(timeout: 3) { button.tap(); return }
        }
    }

    /// A photo opens full screen (zoom, Share, Save to Photos, closed with
    /// its x); a video plays full screen; a file the computer sent opens in
    /// Quick Look under its own name; every named copy goes when its viewer
    /// closes.
    private func viewerScene() throws {
        let photo = element("file.photo")
        for _ in 0..<8 where !photo.waitForExistence(timeout: 2) { app.scrollViews.firstMatch.swipeDown() }
        XCTAssertTrue(photo.waitForExistence(timeout: 30), "no photo in the chat")
        reveal(photo)
        photo.tap()
        let image = element("viewer.image")
        let opened = image.waitForExistence(timeout: 15)
        if !opened {
            shot("76-debug-after-tap")
            if let shots { try? app.debugDescription.write(to: shots.appendingPathComponent("76-debug.png.txt"), atomically: true, encoding: .utf8) }
        }
        XCTAssertTrue(opened, "tapping a photo did not open the viewer (Quick Look of the vault's file?)")
        XCTAssertTrue(app.buttons["Share"].exists, "the viewer has no Share")
        XCTAssertTrue(app.buttons["Save to Photos"].exists, "the viewer has no Save to Photos")
        XCTAssertEqual(try computer("named-copies"), "1", "the viewer was not given one named copy")
        image.doubleTap()
        XCTAssertEqual(image.value as? String, "zoomed", "a double tap did not zoom")
        image.doubleTap()
        XCTAssertEqual(image.value as? String, "fit")
        shot("76-viewer-photo")
        // The chat's rows read again under the open viewer: the link's state
        // changes (the relay stopped, then started again), and the viewer
        // stays (a row that forgets its state when read again would close it;
        // the planted bug WU8). Switching the appearance does not make the
        // rows be read again: tried, it did not witness WU8.
        _ = try computer("stop-relay")
        Thread.sleep(forTimeInterval: 3)
        XCTAssertTrue(element("viewer.image").exists, "the viewer closed when the chat was drawn again")
        _ = try computer("start-relay")
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(element("viewer.image").exists, "the viewer closed when the chat was drawn again")
        app.buttons["Save to Photos"].tap()
        allowPhotosIfAsked()
        let said = element("viewer.said")
        XCTAssertTrue(said.waitForExistence(timeout: 20), "saving said nothing")
        XCTAssertEqual(said.label, "Saved to Photos.", "the photo was not saved: \(said.label)")
        shot("77-viewer-saved")
        app.buttons["Close"].tap()
        XCTAssertTrue(element("viewer.photo").waitForNonExistence(timeout: 10), "the viewer did not close")
        XCTAssertEqual(try computer("named-copies", until: { $0 == "0" }, timeout: 20), "0", "the closed viewer's copy was left behind")
        scene("M5a a photo opened full screen (zoom by double tap, Share, Save to Photos saved it), closed with its x; its named copy went")
        // The relay was started again under the viewer: connected again
        // before anything else is sent.
        let reconnected = NSPredicate { _, _ in
            !self.app.staticTexts["Connecting…"].exists && !self.app.staticTexts["Computer offline"].exists
        }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: reconnected, object: nil)], timeout: 60), .completed,
                       "the link did not come back after the relay was started again")

        let video = element("file.video")
        XCTAssertTrue(video.waitForExistence(timeout: 30), "no video in the chat")
        // The keyboard may cover it (the scroll to it ignores the keyboard):
        // the list is scrolled until the row is above the composer.
        reveal(video)
        video.tap()
        // (The system's player hides the viewer's own identifier: the viewer
        // is found by its bar, which only it has.)
        let playing = app.buttons["Save to Photos"].waitForExistence(timeout: 15)
        if !playing, let shots { try? app.debugDescription.write(to: shots.appendingPathComponent("78-debug.png.txt"), atomically: true, encoding: .utf8) }
        XCTAssertTrue(playing, "tapping a video did not open the player")
        XCTAssertTrue(app.buttons["Share"].exists)
        shot("78-viewer-video")
        app.buttons["Close"].tap()
        XCTAssertTrue(app.buttons["Save to Photos"].waitForNonExistence(timeout: 10), "the player did not close")
        XCTAssertEqual(try computer("named-copies", until: { $0 == "0" }, timeout: 20), "0", "the closed player's copy was left behind")
        scene("M5b a video played full screen, closed; its named copy went")

        // (Build 3) a video the computer sends, and the one the phone sent:
        // each a tile with its frame, a play button and its duration.
        send("LABSENDVIDEO please send me the video")
        let videos = app.buttons.matching(identifier: "file.video")
        let both = NSPredicate { _, _ in videos.count >= 2 }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: both, object: nil)], timeout: 90), .completed,
                       "the video the computer sent is not in the chat")
        let received = videos.element(boundBy: videos.count - 1)
        reveal(received)
        let posterShown = NSPredicate(format: "label == %@", "Video, 0:04")
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: posterShown, object: received)], timeout: 30), .completed,
                       "the received video shows no poster with its duration: \(received.label)")
        let sent = videos.element(boundBy: 0)
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", "Video, 0:01"), object: sent)],
                                        timeout: 30), .completed, "the sent video shows no poster with its duration: \(sent.label)")
        shot("86-video-tiles")
        _ = try computer("dark")
        Thread.sleep(forTimeInterval: 1)
        shot("87-video-tiles-dark")
        _ = try computer("light")
        received.tap()
        XCTAssertTrue(app.buttons["Save to Photos"].waitForExistence(timeout: 15), "tapping the received video's tile did not open the player")
        app.buttons["Close"].tap()
        XCTAssertTrue(app.buttons["Save to Photos"].waitForNonExistence(timeout: 10), "the player did not close")
        scene("M10 videos as tiles: the received one \"\(received.label)\", the sent one \"\(sent.label)\", light and dark; a tap opens the player")

        send("LABSENDFILE please send me the file")
        let document = element("file.document")
        XCTAssertTrue(document.waitForExistence(timeout: 120), "the file the computer sent is not shown")
        document.tap()
        // Quick Look's own bar is named after the file it was given (found by
        // the planted bug WU7: the chat's row "lab-doc.txt" behind Quick Look
        // also matched a static text, so the vault's nameless file passed).
        let named = app.navigationBars["lab-doc"].waitForExistence(timeout: 15) || app.navigationBars["lab-doc.txt"].exists
        if !named, let shots { try? app.debugDescription.write(to: shots.appendingPathComponent("79-debug.png.txt"), atomically: true, encoding: .utf8) }
        XCTAssertTrue(named, "Quick Look does not show the file's own name")
        Thread.sleep(forTimeInterval: 2)
        shot("79-quicklook-named")
        if let shots { try? app.debugDescription.write(to: shots.appendingPathComponent("79-quicklook.png.txt"), atomically: true, encoding: .utf8) }
        // Quick Look's own close button (its label differs between systems).
        var closed = false
        let quickLookDone = app.buttons["QLOverlayDoneButtonAccessibilityIdentifier"].firstMatch
        if quickLookDone.exists { quickLookDone.tap(); closed = true }
        for word in ["close", "Done", "Close", "Dismiss", "Chiudi", "Fine"] where !closed {
            let button = app.buttons[word].firstMatch
            if button.exists { button.tap(); closed = true }
        }
        if !closed { app.swipeDown(velocity: .fast) }
        XCTAssertEqual(try computer("named-copies", until: { $0 == "0" }, timeout: 20), "0", "Quick Look's copy was left behind")
        scene("M5c the file the computer sent opened in Quick Look as lab-doc.txt; its copy went when it closed")

        // 8. A voice note.
        app.buttons["Record a voice note"].tap()
        let sendVoice = app.buttons["Send the voice note"]
        XCTAssertTrue(sendVoice.waitForExistence(timeout: 15), "recording did not start")
        Thread.sleep(forTimeInterval: 1)
        sendVoice.tap()
        let bubble = element("voice.bubble")
        XCTAssertTrue(bubble.waitForExistence(timeout: 60), "the voice note is not shown as its bubble")
        let notice = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "voice message")).firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 120), "the computer did not take it as a voice note")
        let note = try computer("voice-note")
        XCTAssertTrue(note.hasPrefix("ogg-opus "), "the note the phone sent is not Ogg Opus: \(note)")
        XCTAssertTrue(note.contains(" fits=yes"), "the note is more than 150 KB a minute: \(note)")
        XCTAssertTrue(note.contains(" decode=clean"), "the note does not decode cleanly: \(note)")
        scene("M7 a voice note left as Ogg Opus, the computer took it as a voice note (no transcription in the laboratory): \(note)")
        reveal(bubble)
        element("voice.play").tap()
        let pausing = app.buttons["Pause voice note"].waitForExistence(timeout: 10)
        if !pausing, let shots {
            try? app.debugDescription.write(to: shots.appendingPathComponent("81-debug.png.txt"), atomically: true, encoding: .utf8)
            shot("81-debug")
        }
        XCTAssertTrue(pausing, "the voice note does not play")
        Thread.sleep(forTimeInterval: 2.5)
        let time = element("voice.time")
        XCTAssertFalse(time.label.hasPrefix("0:00 /"), "the elapsed time does not move: \(time.label)")
        shot("81-voice-playing")
        _ = try computer("dark")
        Thread.sleep(forTimeInterval: 1)
        shot("82-voice-playing-dark")
        _ = try computer("light")
        app.buttons["Pause voice note"].tap()
        XCTAssertTrue(app.buttons["Play voice note"].waitForExistence(timeout: 10), "the voice note does not pause")
        let bar = app.sliders["voice.progress"].firstMatch
        bar.adjust(toNormalizedSliderPosition: 0.5)
        Thread.sleep(forTimeInterval: 1)
        let half = time.label
        XCTAssertFalse(half.hasPrefix("0:00 /") || half.hasPrefix("0:01 /") || half.hasPrefix("0:02 /"), "a drag of the bar did not move the note: \(half)")
        shot("83-voice-paused-dragged")
        scene("M8 the voice note played in its bubble (Pause, elapsed time moving), dragged to \(half), light and dark")
    }

    /// The tray in Italian: the switch, and a video in progress (cancelled).
    func test2ItalianTray() throws {
        try launch(language: "it")
        XCTAssertTrue(element("composer.attach").waitForExistence(timeout: 60), "the paired chat is not there")
        pickMedia("Libreria foto")
        XCTAssertTrue(element("composer.fullQuality").waitForExistence(timeout: 30))
        XCTAssertTrue(app.staticTexts["Qualità originale"].exists, "the switch is not in Italian")
        let toggle = element("composer.fullQuality").switches.firstMatch
        (toggle.exists ? toggle : element("composer.fullQuality")).tap()
        pickMedia("Libreria foto")
        pickMedia("Libreria foto")
        let compressing = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Compressione…")).firstMatch
        XCTAssertTrue(compressing.waitForExistence(timeout: 60), "no progress is shown in Italian")
        shot("75-media-tray-it")
        app.buttons["Annulla lab-long.mov"].tap()
        XCTAssertTrue(element("composer.preparing").waitForNonExistence(timeout: 10))
        // (Build 3, the coordinator's rule) this scene makes its own state: the
        // two photos in its tray go compressed (the switch off again: the
        // laboratory's relays carry at most 256 KB), and the viewer opens on the
        // newest photo, brought above the tray and the keyboard first. Before,
        // it opened a photo the English scene had sent, wherever that one
        // was (in a passing run it was above the screen and not hittable).
        (toggle.exists ? toggle : element("composer.fullQuality")).tap()
        let composer = element("composer.text")
        composer.tap()
        composer.typeText("Foto in italiano")
        app.buttons["Invia"].tap()
        XCTAssertTrue(app.staticTexts["Foto in italiano"].waitForExistence(timeout: 30), "the Italian photos were not sent")
        // Its newest photo: the last photo row, above its caption.
        let photos = app.buttons.matching(identifier: "file.photo")
        let photo = photos.element(boundBy: max(photos.count - 1, 0))
        XCTAssertTrue(photo.waitForExistence(timeout: 30), "the Italian scene's own photos are not in the chat")
        reveal(photo)
        XCTAssertTrue(photo.isHittable, "the Italian scene's photo cannot be tapped: \(photo.frame)")
        // (Build 3, the coordinator's rule) what the screen was at the tap, and
        // after it when the viewer does not open: the first build-3 run failed
        // here once, after the English scene had stopped early.
        shot("80-it-before-tap")
        if let shots { try? "frame \(photo.frame) hittable \(photo.isHittable)\n\(app.debugDescription)".write(to: shots.appendingPathComponent("80-it-before-tap.png.txt"), atomically: true, encoding: .utf8) }
        photo.tap()
        let viewerOpened = element("viewer.image").waitForExistence(timeout: 15)
        if !viewerOpened {
            shot("80-it-after-tap-debug")
            if let shots { try? app.debugDescription.write(to: shots.appendingPathComponent("80-it-after-tap-debug.png.txt"), atomically: true, encoding: .utf8) }
        }
        XCTAssertTrue(viewerOpened, "tapping a photo in the Italian chat did not open the viewer")
        app.buttons["Salva in Foto"].tap()
        // (Build 3) asked here too when the English scene did not get as far.
        allowPhotosIfAsked()
        let said = element("viewer.said")
        XCTAssertTrue(said.waitForExistence(timeout: 20))
        XCTAssertEqual(said.label, "Salvato in Foto.")
        shot("80-viewer-it")
        app.buttons["Chiudi"].tap()
        // The voice note's bubble in Italian, light and dark: (build 3) the
        // scene's own note, recorded and sent here (it played the English
        // scene's before, wherever that was: the first run with the scene's
        // own photos found the chat scrolled to its top).
        let bubbles = app.descendants(matching: .any).matching(identifier: "voice.bubble")
        let bubblesBefore = bubbles.count
        app.buttons["Registra un vocale"].tap()
        let sendVoice = app.buttons["Invia il vocale"]
        XCTAssertTrue(sendVoice.waitForExistence(timeout: 15), "recording did not start in Italian")
        Thread.sleep(forTimeInterval: 1)
        sendVoice.tap()
        let newBubble = NSPredicate { _, _ in bubbles.count > bubblesBefore }
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: newBubble, object: nil)], timeout: 60), .completed,
                       "the Italian scene's voice note is not shown as its bubble")
        let bubble = bubbles.element(boundBy: bubbles.count - 1)
        reveal(bubble)
        let plays = app.buttons.matching(identifier: "voice.play")
        plays.element(boundBy: plays.count - 1).tap()
        let pausing = app.buttons["Metti in pausa il vocale"].waitForExistence(timeout: 10)
        if !pausing, let shots {
            try? app.debugDescription.write(to: shots.appendingPathComponent("84-debug.png.txt"), atomically: true, encoding: .utf8)
            shot("84-debug")
        }
        XCTAssertTrue(pausing, "the voice note does not play in Italian")
        Thread.sleep(forTimeInterval: 2)
        shot("84-voice-it")
        _ = try computer("dark")
        Thread.sleep(forTimeInterval: 1)
        shot("85-voice-it-dark")
        _ = try computer("light")
        app.buttons["Metti in pausa il vocale"].tap()
        scene("M9 the voice bubble in Italian, light and dark")
        // (Build 3) the video tiles in Italian, light and dark: the scene's own
        // short video (its fourth pick, lab-clip.mov), sent compressed here.
        pickMedia("Libreria foto")
        XCTAssertTrue(element("composer.file").waitForExistence(timeout: 60), "the Italian scene's short video is not in the composer")
        let videoCaption = element("composer.text")
        videoCaption.tap()
        videoCaption.typeText("Video in italiano")
        app.buttons["Invia"].tap()
        XCTAssertTrue(app.staticTexts["Video in italiano"].waitForExistence(timeout: 60), "the Italian video was not sent")
        let videos = app.buttons.matching(identifier: "file.video")
        let video = videos.element(boundBy: max(videos.count - 1, 0))
        XCTAssertTrue(video.waitForExistence(timeout: 30), "no video in the Italian chat")
        reveal(video)
        let shown = NSPredicate(format: "label BEGINSWITH %@", "Video, 0:")
        XCTAssertEqual(XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: shown, object: video)], timeout: 30), .completed,
                       "the video shows no poster in Italian: \(video.label)")
        shot("88-video-tiles-it")
        _ = try computer("dark")
        Thread.sleep(forTimeInterval: 1)
        shot("89-video-tiles-it-dark")
        _ = try computer("light")
        scene("M11 the video tiles in Italian (\"\(video.label)\"), light and dark")
        scene("M6 the tray in Italian: \"Qualità originale\" and a video in progress (\"Compressione…\"), cancelled")
    }
}
