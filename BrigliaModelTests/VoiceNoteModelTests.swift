import AVFoundation
import XCTest

/// (Media slice) voice
/// notes as Ogg Opus at 16 kbit/s, and their bubble's player. New subjects:
/// the planted bugs W47 onwards are their evidence (VN0 in
/// MediaSliceModelTests.swift also runs on the old code).
final class VoiceNoteModelTests: MediaTestCase {

    // MARK: The format

    /// VN1. The file as RFC 7845 sets it out: OpusHead (mono, pre-skip,
    /// 16 kHz), OpusTags, then audio pages; the first page begins the
    /// stream, only the last ends it, pages are numbered in order, every
    /// checksum holds, granule positions never go back, and the last one
    /// ends where the sound ends.
    func testOggPagesAreWellFormed() throws {
        let recording = try speechLike(seconds: 12.5, rate: 16_000)
        defer { try? FileManager.default.removeItem(at: recording) }
        let data = try VoiceCoding.encode(fileAt: recording)
        let reader = try OggOpusReader(data)
        XCTAssertEqual(reader.channels, 1)
        XCTAssertEqual(reader.inputRate, 16_000)
        XCTAssertEqual(reader.preSkip, 312, "the pre-skip is not the encoder's priming (104 frames at 16 kHz, 312 at 48 kHz)")
        XCTAssertEqual(reader.duration, 12.5, accuracy: 0.000_1, "the last granule position does not end where the sound ends")
        let pages = Self.pages(data)
        XCTAssertGreaterThanOrEqual(pages.count, 4)
        XCTAssertEqual(pages.map(\.flags), [0x02] + Array(repeating: 0, count: pages.count - 2) + [0x04])
        XCTAssertEqual(pages.map(\.sequence), Array(0..<UInt32(pages.count)))
        XCTAssertEqual(pages[0].granule, 0)
        XCTAssertEqual(pages[1].granule, 0)
        for (earlier, later) in zip(pages.dropFirst(2), pages.dropFirst(3)) {
            XCTAssertLessThanOrEqual(earlier.granule, later.granule, "a granule position goes back")
        }
        // Every audio page but the last: the 48 kHz samples of the 20 ms
        // packets it completes.
        var packets = 0
        for page in pages.dropFirst(2).dropLast() {
            packets += page.packets
            XCTAssertEqual(page.granule, Int64(packets * 960))
        }
        XCTAssertEqual(pages.last!.granule, 312 + 600_000)
    }

    /// VN2. What is decoded is what was recorded: its length to the sample
    /// (pre-skip and end trimmed), and its pitch (a 440 Hz tone).
    func testDecodedNoteIsTheRecording() throws {
        let rate = 16_000.0
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        let tone = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
        tone.frameLength = 48_000
        for i in 0..<48_000 { tone.floatChannelData![0][i] = Float(0.5 * sin(2 * .pi * 440 * Double(i) / rate)) }
        let decoded = try VoiceCoding.decode(VoiceCoding.encode(tone))
        XCTAssertEqual(decoded.frameLength, 48_000, "the decoded note is not as long as the recording")
        let samples = Array(UnsafeBufferPointer(start: decoded.floatChannelData![0], count: Int(decoded.frameLength)))
        let middle = samples[8_000..<40_000]
        let crossings = zip(middle, middle.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        XCTAssertEqual(Double(crossings) / 2.0, 440, accuracy: 10, "the decoded tone is not 440 Hz")
        // In time with the recording (the decoder's delay taken off): at a
        // delay of the pre-skip's 104 samples the 440 Hz tone is out of phase.
        let original = UnsafeBufferPointer(start: tone.floatChannelData![0], count: 48_000)
        var dot = 0.0, a2 = 0.0, b2 = 0.0
        for i in 8_000..<40_000 {
            dot += Double(samples[i] * original[i]); a2 += Double(samples[i] * samples[i]); b2 += Double(original[i] * original[i])
        }
        XCTAssertGreaterThan(dot / (a2 * b2).squareRoot(), 0.9, "the decoded note is not in time with the recording")
        let rms = sqrt(middle.reduce(0) { $0 + Double($1 * $1) } / Double(middle.count))
        XCTAssertEqual(rms, 0.5 / 2.0.squareRoot(), accuracy: 0.1, "the decoded tone is not as loud as the recording")
        // As the player gets it: a WAV in memory that AVAudioPlayer takes.
        let player = try AVAudioPlayer(data: VoiceCoding.wav(decoded))
        XCTAssertEqual(player.duration, 3, accuracy: 0.01)
    }

    /// VN3. A damaged note is refused, not played as noise: one byte of a
    /// page changed fails its checksum.
    func testDamagedNoteIsRefused() throws {
        let recording = try speechLike(seconds: 2)
        defer { try? FileManager.default.removeItem(at: recording) }
        var data = try VoiceCoding.encode(fileAt: recording)
        data[data.count - 10] ^= 0x5A
        XCTAssertThrowsError(try OggOpusReader(data)) { XCTAssertEqual($0 as? VoiceCodingError, .notOggOpus) }
        XCTAssertThrowsError(try VoiceCoding.playable(data))
    }

    /// VN4. Audio that is not Ogg (a voice note the computer sent in another
    /// format) is played as it is kept.
    func testOtherAudioIsPlayedAsItIs() throws {
        let other = Data("RIFF....WAVEfmt ".utf8)
        XCTAssertEqual(try VoiceCoding.playable(other), other)
    }

    /// VN5. A note's length before it plays, from its last page.
    func testLengthBeforePlaying() async throws {
        let recording = try speechLike(seconds: 7.5, rate: 16_000)
        defer { try? FileManager.default.removeItem(at: recording) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("note-\(UUID().uuidString)")
        try VoiceCoding.encode(fileAt: recording).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let length = await VoiceCoding.length(of: url)
        XCTAssertEqual(try XCTUnwrap(length), 7.5, accuracy: 0.000_1)
    }

    /// VN6. The bit rate: a minute of speech is 16 kbit/s on average (12 to
    /// 20), about 120 KB, never the old AAC's 271 KB.
    func testBitRateIsWhatsApps() throws {
        let recording = try speechLike(seconds: 60)
        defer { try? FileManager.default.removeItem(at: recording) }
        let data = try VoiceCoding.encode(fileAt: recording)
        let kbits = Double(data.count * 8) / 60 / 1000
        XCTAssertGreaterThanOrEqual(kbits, 12, "the voice note is \(kbits) kbit/s")
        XCTAssertLessThanOrEqual(kbits, 20, "the voice note is \(kbits) kbit/s")
    }

    // MARK: The player

    /// VP1. Play, pause, play again: the same note, from where it was.
    @MainActor
    func testPlayPauseResume() {
        let (player, outputs, sessions) = Self.player()
        let note = URL(fileURLWithPath: "/notes/a")
        player.toggle(note)
        XCTAssertEqual(player.phase, .playing)
        XCTAssertTrue(player.isCurrent(note))
        XCTAssertEqual(player.duration, 12)
        outputs.made[0].currentTime = 4
        player.tick()
        XCTAssertEqual(player.position, 4)
        player.toggle(note)
        XCTAssertEqual(player.phase, .paused)
        XCTAssertFalse(outputs.made[0].isPlaying)
        player.toggle(note)
        XCTAssertEqual(player.phase, .playing)
        XCTAssertEqual(outputs.made.count, 1, "resuming loaded the note again")
        XCTAssertEqual(outputs.made[0].currentTime, 4, "resuming did not go on from where it was")
        XCTAssertEqual(sessions.values.first, true)
    }

    /// VP2. Starting another note stops the one playing: never two at once.
    @MainActor
    func testAnotherNoteStopsTheFirst() {
        let (player, outputs, _) = Self.player()
        player.toggle(URL(fileURLWithPath: "/notes/a"))
        // (Codex round 1) the first note's end as its player would call it
        // late: the closure it was given, saved before the switch.
        let lateFinish = outputs.made[0].onFinish
        player.toggle(URL(fileURLWithPath: "/notes/b"))
        XCTAssertEqual(outputs.made.count, 2)
        XCTAssertFalse(outputs.made[0].isPlaying, "two notes play at once")
        XCTAssertTrue(outputs.made[0].stopped)
        XCTAssertTrue(outputs.made[1].isPlaying)
        XCTAssertTrue(player.isCurrent(URL(fileURLWithPath: "/notes/b")))
        // The first one's end, coming late, changes nothing.
        XCTAssertNotNil(lateFinish)
        lateFinish?()
        XCTAssertEqual(player.phase, .playing)
        XCTAssertTrue(player.isCurrent(URL(fileURLWithPath: "/notes/b")), "a late end of the first note stopped the second")
    }

    /// VP3. Played to its end: no note is current, the bar is back at the
    /// start, and the audio session is let go.
    @MainActor
    func testEndOfNote() {
        let (player, outputs, sessions) = Self.player()
        player.toggle(URL(fileURLWithPath: "/notes/a"))
        outputs.made[0].finishPlaying()
        XCTAssertNil(player.current)
        XCTAssertNil(player.phase)
        XCTAssertEqual(player.position, 0)
        XCTAssertEqual(sessions.values.last, false)
    }

    /// VP4. Dragging the bar: the playing note moves there; a note that is
    /// not playing becomes the current one, paused there; never past its end.
    @MainActor
    func testSeek() {
        let (player, outputs, _) = Self.player()
        let a = URL(fileURLWithPath: "/notes/a")
        let b = URL(fileURLWithPath: "/notes/b")
        player.toggle(a)
        player.seek(a, to: 6)
        XCTAssertEqual(outputs.made[0].currentTime, 6)
        XCTAssertEqual(player.position, 6)
        XCTAssertEqual(player.phase, .playing)
        player.seek(b, to: 30)
        XCTAssertTrue(outputs.made[0].stopped, "the note playing kept playing")
        XCTAssertTrue(player.isCurrent(b))
        XCTAssertEqual(player.phase, .paused)
        XCTAssertEqual(outputs.made[1].currentTime, 12, "a drag went past the note's end")
        player.toggle(b)
        XCTAssertEqual(outputs.made[1].currentTime, 12)
        XCTAssertEqual(player.phase, .playing)
    }

    /// VP5. Leaving the chat, or the note's message no longer in it, stops it.
    @MainActor
    func testLeavingStopsPlayback() {
        let (player, outputs, _) = Self.player()
        player.toggle(URL(fileURLWithPath: "/notes/a"))
        player.keep(only: ["/notes/a", "/notes/b"])
        XCTAssertEqual(player.phase, .playing)
        player.keep(only: ["/notes/b"])
        XCTAssertNil(player.current)
        XCTAssertTrue(outputs.made[0].stopped, "a note of a chat no longer shown kept playing")
    }

    /// VP6. Paused by the system (a call): shown paused at its position.
    @MainActor
    func testSystemPauseIsShown() {
        let (player, outputs, _) = Self.player()
        player.toggle(URL(fileURLWithPath: "/notes/a"))
        outputs.made[0].currentTime = 3
        outputs.made[0].isPlaying = false
        player.tick()
        XCTAssertEqual(player.phase, .paused)
        XCTAssertEqual(player.position, 3)
    }

    /// VP7. A note that cannot be played says so, and nothing is current.
    @MainActor
    func testUnplayableNote() {
        let outputs = Outputs()
        let player = VoicePlayer(open: { url in
            if url.path == "/notes/bad" { throw VoiceCodingError.notOggOpus }
            return outputs.make()
        }, session: { _ in }, ticks: false)
        player.toggle(URL(fileURLWithPath: "/notes/a"))
        player.toggle(URL(fileURLWithPath: "/notes/bad"))
        XCTAssertEqual(player.failed, "/notes/bad")
        XCTAssertNil(player.current)
        XCTAssertTrue(outputs.made[0].stopped)
    }

    /// VP8. Playback is heard with the ring switch on silent, as on
    /// WhatsApp: a note the user chose to play (`.playback`, spoken audio).
    @MainActor
    func testPlaybackSessionIsHeardOnSilent() {
        VoicePlayer.liveSession(true)
        defer { VoicePlayer.liveSession(false) }
        XCTAssertEqual(AVAudioSession.sharedInstance().category, .playback)
        XCTAssertEqual(AVAudioSession.sharedInstance().mode, .spokenAudio)
    }

    // MARK: Helpers

    struct Page { let flags: UInt8; let granule: Int64; let sequence: UInt32; let packets: Int }

    static func pages(_ data: Data) -> [Page] {
        let b = [UInt8](data)
        var offset = 0
        var pages: [Page] = []
        while offset + 27 <= b.count {
            let count = Int(b[offset + 26])
            let lacing = b[offset + 27..<offset + 27 + count]
            pages.append(Page(flags: b[offset + 5], granule: Int64(bitPattern: OggOpusReader.u64(b, offset + 6)),
                              sequence: OggOpusReader.u32(b, offset + 18), packets: lacing.filter { $0 < 255 }.count))
            offset += 27 + count + lacing.reduce(0) { $0 + Int($1) }
        }
        return pages
    }

    final class FakeOutput: VoiceOutput {
        var duration: TimeInterval = 12
        var currentTime: TimeInterval = 0
        var isPlaying = false
        var stopped = false
        var onFinish: (() -> Void)?
        var playSucceeds = true
        func play() -> Bool { isPlaying = playSucceeds; return playSucceeds }
        func pause() { isPlaying = false }
        func stop() { isPlaying = false; stopped = true }
        func finishPlaying() { isPlaying = false; onFinish?() }
    }

    final class Outputs {
        var made: [FakeOutput] = []
        func make() -> FakeOutput { let output = FakeOutput(); made.append(output); return output }
    }

    final class Sessions { var values: [Bool] = [] }

    @MainActor
    static func player() -> (VoicePlayer, Outputs, Sessions) {
        let outputs = Outputs()
        let sessions = Sessions()
        let player = VoicePlayer(open: { _ in outputs.make() }, session: { sessions.values.append($0) }, ticks: false)
        return (player, outputs, sessions)
    }
}

final class VoiceIdleTimerTests: XCTestCase {
    @MainActor
    private final class Capture {
        let notifications = NotificationCenter()
        var recording = true
        var disabled = false
        var writes: [Bool] = []
        lazy var timer = VoiceIdleTimer(
            read: { [weak self] in self?.disabled ?? false },
            write: { [weak self] in self?.disabled = $0; self?.writes.append($0) })

        func start() -> VoiceIdleTimer.Session? {
            VoiceIdleTimer.Session(timer: timer, notifications: notifications) { [weak self] in
                self?.recording == true
            }
        }

        let outputs = VoiceNoteModelTests.Outputs()

        func player() -> VoicePlayer {
            let player = VoicePlayer(open: { [outputs] _ in outputs.make() }, session: { _ in },
                                     ticks: false, notifications: notifications)
            player.setDisplayActive(true, timer: timer)
            return player
        }
    }

    @MainActor
    func testOnlyActiveSuccessfulRecordingKeepsDisplayAwake() throws {
        let mic = Capture()
        mic.recording = false
        XCTAssertNil(mic.start())
        mic.recording = true
        let session = try XCTUnwrap(mic.start())
        session.setActive(false)
        XCTAssertEqual(mic.writes, [])
        session.setActive(true)
        session.setActive(true)
        XCTAssertTrue(mic.disabled)
        session.setActive(false)
        session.setActive(false)
        XCTAssertFalse(mic.disabled)
        session.setActive(true)
        XCTAssertTrue(mic.disabled)
        session.end() // Discard
        session.end()
        session.setActive(true)
        XCTAssertEqual(mic.writes, [true, false, true, false])
    }

    @MainActor
    func testStoppedRecordingStaysReleasedDuringEncoding() throws {
        let mic = Capture()
        let session = try XCTUnwrap(mic.start())
        session.setActive(true)
        session.end()
        XCTAssertFalse(mic.disabled)
        // The composer still reports recording until encoding and confirmation finish.
        session.setActive(false)
        session.setActive(true)
        XCTAssertEqual(mic.writes, [true, false])
    }

    @MainActor
    func testLostRecordingCannotReacquireOnReturn() throws {
        let mic = Capture()
        let session = try XCTUnwrap(mic.start())
        session.setActive(true)
        session.setActive(false)
        mic.recording = false
        session.setActive(true)
        mic.recording = true
        session.setActive(true)
        XCTAssertEqual(mic.writes, [true, false])
    }

    @MainActor
    func testSilentLossReleasesWhileActive() throws {
        let mic = Capture()
        let session = try XCTUnwrap(mic.start())
        session.setActive(true)
        session.checkRecording()
        XCTAssertTrue(mic.disabled)
        mic.recording = false
        session.checkRecording()
        XCTAssertEqual(mic.writes, [true, false])
    }

    @MainActor
    func testInterruptionEndsHoldEvenBeforeRecorderReportsLoss() throws {
        let mic = Capture()
        let session = try XCTUnwrap(mic.start())
        session.setActive(true)
        for type in [AVAudioSession.InterruptionType.began, .ended] {
            mic.notifications.post(name: AVAudioSession.interruptionNotification, object: nil,
                                   userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
            XCTAssertFalse(mic.disabled)
            session.setActive(true)
        }
        XCTAssertEqual(mic.writes, [true, false])
    }

    @MainActor
    func testAlreadyDisabledIdleTimerIsPreserved() throws {
        let mic = Capture()
        mic.disabled = true
        let session = try XCTUnwrap(mic.start())
        session.setActive(true)
        session.setActive(false)
        session.setActive(true)
        session.end()
        XCTAssertTrue(mic.disabled)
        XCTAssertEqual(mic.writes, [])
    }

    @MainActor
    func testReplacementIgnoresLateEndAndReleasesOnTeardown() async {
        let mic = Capture()
        var first = mic.start()
        first?.setActive(true)
        var next = mic.start()
        XCTAssertFalse(mic.disabled)
        next?.setActive(true)
        first?.end()
        first?.setActive(false)
        first = nil
        // Drain the previous owner's queued cleanup before checking the new hold.
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        XCTAssertTrue(mic.disabled)
        weak var owner = next
        next = nil
        XCTAssertNil(owner)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        XCTAssertEqual(mic.writes, [true, false, true, false])
    }

    // MARK: Playback

    @MainActor
    func testPlaybackPlayPauseResumeAndFinish() {
        let capture = Capture()
        let player = capture.player()
        let note = URL(fileURLWithPath: "/notes/a")
        player.seek(note, to: 2)
        XCTAssertEqual(capture.writes, [])
        player.toggle(note)
        XCTAssertTrue(capture.disabled)
        player.toggle(note)
        XCTAssertFalse(capture.disabled)
        player.toggle(note)
        XCTAssertTrue(capture.disabled)
        capture.outputs.made[0].finishPlaying()
        XCTAssertEqual(capture.writes, [true, false, true, false])
    }

    @MainActor
    func testFailedPlaybackNeverHoldsDisplay() {
        let capture = Capture()
        let player = capture.player()
        let note = URL(fileURLWithPath: "/notes/a")
        player.seek(note, to: 3)
        capture.outputs.made[0].playSucceeds = false
        player.toggle(note)
        XCTAssertEqual(player.failed, note.path)
        XCTAssertEqual(capture.writes, [])
    }

    @MainActor
    func testPlaybackReplacementRemovalAndStop() throws {
        let capture = Capture()
        let player = capture.player()
        let a = URL(fileURLWithPath: "/notes/a")
        let b = URL(fileURLWithPath: "/notes/b")
        player.toggle(a)
        let lateFinish = try XCTUnwrap(capture.outputs.made[0].onFinish)
        player.seek(b, to: 1)
        XCTAssertFalse(capture.disabled)
        player.toggle(a)
        lateFinish()
        XCTAssertTrue(capture.disabled)
        player.keep(only: [b.path])
        XCTAssertFalse(capture.disabled)
        player.toggle(b)
        player.stop()
        XCTAssertEqual(capture.writes, [true, false, true, false, true, false])
    }

    @MainActor
    func testPlaybackSystemPauseAndInterruption() {
        let capture = Capture()
        let player = capture.player()
        let note = URL(fileURLWithPath: "/notes/a")
        player.toggle(note)
        let output = capture.outputs.made[0]
        output.isPlaying = false
        player.tick()
        XCTAssertFalse(capture.disabled)
        player.toggle(note)
        XCTAssertTrue(capture.disabled)
        for type in [AVAudioSession.InterruptionType.began, .ended] {
            capture.notifications.post(name: AVAudioSession.interruptionNotification, object: nil,
                                       userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue])
            XCTAssertFalse(capture.disabled)
            player.setDisplayActive(true, timer: capture.timer)
        }
        XCTAssertTrue(output.isPlaying)
        XCTAssertEqual(capture.writes, [true, false, true, false])
    }

    @MainActor
    func testPlaybackReactivationChecksOutput() {
        let capture = Capture()
        let player = capture.player()
        player.toggle(URL(fileURLWithPath: "/notes/a"))
        let output = capture.outputs.made[0]
        player.setDisplayActive(false, timer: capture.timer)
        XCTAssertFalse(capture.disabled)
        XCTAssertTrue(output.isPlaying)
        player.setDisplayActive(true, timer: capture.timer)
        XCTAssertTrue(capture.disabled)
        player.setDisplayActive(false, timer: capture.timer)
        output.isPlaying = false
        XCTAssertEqual(player.phase, .playing)
        player.setDisplayActive(true, timer: capture.timer)
        XCTAssertFalse(output.isPlaying)
        XCTAssertEqual(capture.writes, [true, false, true, false])
    }

    @MainActor
    func testPlaybackOwnerLossReleasesDisplay() async {
        let capture = Capture()
        var player: VoicePlayer? = capture.player()
        player?.toggle(URL(fileURLWithPath: "/notes/a"))
        XCTAssertTrue(capture.disabled)
        weak var owner = player
        player = nil
        XCTAssertNil(owner)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        XCTAssertEqual(capture.writes, [true, false])
    }

    @MainActor
    func testRecordingAndPlaybackReleaseIndependently() throws {
        let capture = Capture()
        let player = capture.player()
        let note = URL(fileURLWithPath: "/notes/a")
        let recording = try XCTUnwrap(capture.start())
        recording.setActive(true)
        player.toggle(note)
        recording.end()
        XCTAssertEqual(capture.writes, [true])
        player.stop()
        XCTAssertFalse(capture.disabled)

        player.toggle(note)
        let first = try XCTUnwrap(capture.start())
        first.setActive(true)
        let replacement = try XCTUnwrap(capture.start())
        replacement.setActive(true)
        first.end()
        player.stop()
        XCTAssertEqual(capture.writes, [true, false, true])
        replacement.end()
        XCTAssertEqual(capture.writes, [true, false, true, false])
    }

    @MainActor
    func testPlaybackPreservesDisabledIdleTimer() {
        let capture = Capture()
        capture.disabled = true
        let player = capture.player()
        player.toggle(URL(fileURLWithPath: "/notes/a"))
        player.stop()
        XCTAssertTrue(capture.disabled)
        XCTAssertEqual(capture.writes, [])
    }
}
