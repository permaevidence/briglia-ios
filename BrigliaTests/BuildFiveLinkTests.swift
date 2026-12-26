import BrigliaLink
import XCTest

/// Build 5 (owner request of 2026-12-06), the link layer's side:
/// - B5-H1…H6: the relay hub when the app goes behind and comes back
///   (`RelayHub.rest`, `RelayHub.wake`);
/// - B5-F1…F4: a voice note recorded with files in the composer goes with
///   them, after their caption (`PhoneHost.sendFiles`, `trailing`;
///   `ChatFront.finishRecording`), and a batch with chosen ids is stored once.
final class BuildFiveLinkTests: XCTestCase {
    // MARK: The relay hub

    private func hub(_ factory: ScriptedFactory, relays: Int = 1) -> RelayHub {
        var entropy = SystemEntropy()
        let key = LinkSecretKey.generate(entropy: &entropy)
        let addresses = (0..<relays).compactMap { RelayAddress("ws://127.0.0.1:\(7100 + $0)") }
        return RelayHub(addresses: addresses, identity: key, factory: factory, jitter: { 1 }, sink: { _, _, _ in true })
    }

    private func at(_ seconds: Double) -> LinkTime {
        LinkTime(milliseconds: 1_800_000_000_000 + Int64(seconds * 1000))
    }

    /// B5-H1. A relay whose wait grew while the app was behind is dialled at
    /// once when the app comes back, not when its wait ends.
    func testWakeDialsAWaitingRelayAtOnce() {
        let factory = ScriptedFactory()
        let hub = hub(factory)
        hub.start(now: at(0))
        // Four failures in a row: the next wait is 8 s.
        var serial = 1
        var time = 0.0
        for wait in [1.0, 2.0, 4.0] {
            _ = hub.socketEvent(line: 0, serial: serial, .closed, now: at(time))
            time += wait
            _ = hub.tick(now: at(time))
            serial += 1
        }
        _ = hub.socketEvent(line: 0, serial: serial, .closed, now: at(time))
        XCTAssertEqual(factory.sockets.count, 4)
        _ = hub.tick(now: at(time + 1))
        XCTAssertEqual(factory.sockets.count, 4, "the wait was not 8 s")
        hub.wake(now: at(time + 1))
        XCTAssertEqual(factory.sockets.count, 5, "the waiting relay was not dialled at the return")
    }

    /// B5-H2. A connection that looks up when the app comes back must answer
    /// a ping within `probeTimeout`: one the system cut while the app was
    /// suspended is given up and dialled again within seconds, not after two
    /// ping intervals.
    func testWakeProbesAConnectionThatLooksUp() {
        let factory = ScriptedFactory()
        let hub = hub(factory)
        hub.start(now: at(0))
        _ = hub.socketEvent(line: 0, serial: 1, .opened, now: at(0))
        _ = hub.socketEvent(line: 0, serial: 1, .text(Array(#"["EOSE","briglia"]"#.utf8)), now: at(0))
        XCTAssertEqual(hub.upCount, 1)
        // Back after 20 s (no keep-alive ping is due yet).
        hub.wake(now: at(20))
        XCTAssertEqual(factory.sockets[0].pings, 1, "no ping was sent at the return")
        _ = hub.tick(now: at(23.9))
        XCTAssertFalse(factory.sockets[0].closed)
        _ = hub.tick(now: at(24))
        XCTAssertTrue(factory.sockets[0].closed, "a connection that did not answer within the probe time was kept")
        XCTAssertEqual(hub.upCount, 0)
        _ = hub.tick(now: at(25))
        XCTAssertEqual(factory.sockets.count, 2, "it was not dialled again after its first short wait")
    }

    /// B5-H3. A connection that answers the probe is kept.
    func testWakeKeepsAConnectionThatAnswers() {
        let factory = ScriptedFactory()
        let hub = hub(factory)
        hub.start(now: at(0))
        _ = hub.socketEvent(line: 0, serial: 1, .opened, now: at(0))
        _ = hub.socketEvent(line: 0, serial: 1, .text(Array(#"["EOSE","briglia"]"#.utf8)), now: at(0))
        hub.wake(now: at(20))
        _ = hub.socketEvent(line: 0, serial: 1, .pong, now: at(20.3))
        _ = hub.tick(now: at(30))
        XCTAssertFalse(factory.sockets[0].closed, "a connection that answered was given up")
        XCTAssertEqual(hub.upCount, 1)
        XCTAssertEqual(factory.sockets.count, 1)
    }

    /// B5-H4. Resting closes every connection, dials nothing while it lasts
    /// (whatever the ticks say), counts no failure, and a hub started while
    /// resting dials nothing either.
    func testRestClosesAndDialsNothingUntilWake() {
        let factory = ScriptedFactory()
        let hub = hub(factory, relays: 2)
        hub.start(now: at(0))
        _ = hub.socketEvent(line: 0, serial: 1, .opened, now: at(0))
        XCTAssertEqual(hub.upCount, 1)
        let events = hub.rest(now: at(1))
        XCTAssertTrue(factory.sockets.allSatisfy(\.closed), "a connection was left open")
        XCTAssertEqual(hub.upCount, 0)
        guard case .connectivity(let up)? = events.first else { return XCTFail("the drop was not said") }
        XCTAssertEqual(up, 0)
        _ = hub.tick(now: at(600))
        XCTAssertEqual(factory.sockets.count, 2, "a relay was dialled while resting")
        hub.wake(now: at(601))
        XCTAssertEqual(factory.sockets.count, 4, "the relays were not dialled at the return")
        XCTAssertEqual(hub.status.map(\.failures), [0, 0], "resting counted as a failure")

        let second = ScriptedFactory()
        let later = self.hub(second)
        _ = later.rest(now: at(0))
        later.start(now: at(0))
        XCTAssertEqual(second.sockets.count, 0, "a hub started while resting dialled")
        later.wake(now: at(1))
        XCTAssertEqual(second.sockets.count, 1)
    }

    /// B5-H5. A relay that said `rate-limited:` keeps its rest at the return.
    func testWakeKeepsARateLimitedRelaysRest() {
        let factory = ScriptedFactory()
        let hub = hub(factory)
        hub.start(now: at(0))
        _ = hub.socketEvent(line: 0, serial: 1, .opened, now: at(0))
        _ = hub.socketEvent(line: 0, serial: 1, .text(Array(#"["CLOSED","briglia","rate-limited: slow down"]"#.utf8)), now: at(0))
        XCTAssertEqual(hub.upCount, 0)
        hub.wake(now: at(10))
        XCTAssertEqual(factory.sockets.count, 1, "a rate-limited relay was dialled before its rest ended")
        hub.wake(now: at(61))
        XCTAssertEqual(factory.sockets.count, 2)
    }

    /// B5-H6. A dial begun before the suspension and never answered is made
    /// again at the return (its connect timeout counted from before).
    func testWakeRedialsAStaleDial() {
        let factory = ScriptedFactory()
        let hub = hub(factory)
        hub.start(now: at(0))
        hub.wake(now: at(1))
        XCTAssertEqual(factory.sockets.count, 1, "a fresh dial was made again")
        hub.wake(now: at(8))
        XCTAssertEqual(factory.sockets.count, 2, "a stale dial was not made again")
        XCTAssertTrue(factory.sockets[0].closed)
    }
}

/// What the test computer took, in order (its events come on the world's queue).
final class Taken: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []
    func add(_ name: String) { lock.lock(); names.append(name); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return names }
}

/// The same with a paired phone and the test computer.
final class BuildFiveSendTests: XCTestCase {
    private var world: TestWorld!
    private var phone: TestPhone!
    private var host: FakeBlobHost!
    private var guardBefore = 0

    override func setUp() async throws {
        BlobHTTP.networkGuard = true
        guardBefore = BlobHTTP.guardRefusals
        world = TestWorld(clock: ManualClock())
        host = try FakeBlobHost()
        guard host.port != 0 else { throw Checks.Failed(failures: ["the fake file host did not start"]) }
        var files = FileConfiguration(blossom: .loopback, hosts: [host.base], vault: MemoryFileVault(), ledger: MemoryUploadLedger())
        files.fetchRetryMilliseconds = [1_000, 2_000]
        phone = TestPhone(world: world, realFiles: true, blobs: files)
    }

    override func tearDown() async throws {
        await phone?.host.stop()
        let refusals = BlobHTTP.guardRefusals
        phone = nil
        world = nil
        host = nil
        if refusals != guardBefore { throw Checks.Failed(failures: ["the network guard refused a request: something tried to leave loopback"]) }
    }

    private func paired() async throws {
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        var checks = Checks()
        await checks.eventually("paired and reconciled") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        try checks.done()
    }

    private func photo() -> OutgoingFile {
        OutgoingFile(bytes: Array("a photo \(UUID().uuidString)".utf8), name: "photo.jpg", mime: "image/jpeg", fileClass: .photo)
    }

    private func voice() -> OutgoingFile {
        OutgoingFile(bytes: Array("a voice note \(UUID().uuidString)".utf8), name: "voice.ogg", mime: "audio/ogg", fileClass: .voice)
    }

    /// B5-F1. Files, their caption, then the voice note: the photo names the
    /// caption, the voice note names nothing (the computer transcribes it
    /// into a message of its own), and the rows are in that order.
    func testVoiceNoteGoesAfterTheFilesAndTheirCaption() async throws {
        var checks = Checks()
        try await paired()
        // What the computer takes, in the order it takes it (the link's order).
        let order = Taken()
        world.act { _, assistant, _ in
            assistant.onEvent = { name, fields in
                guard name == "file" || name == "text" else { return }
                order.add(name == "file" ? fields.first { $0.0 == "name" }?.1 ?? "file" : "text")
            }
        }
        let ids = try await phone.host.sendFiles([photo()], caption: "which one?", trailing: [voice()])
        checks.equal(ids.count, 3)
        await checks.eventually("the computer has both files and the caption") {
            await self.phone.pass(seconds: 1)
            return self.world.act { _, assistant, _ in assistant.files.count == 2 && assistant.texts.contains("which one?") }
        }
        let files = world.act { _, assistant, _ in assistant.files }
        let captionID = world.act { _, assistant, _ in assistant.textIDs.last }
        checks.equal(files.map(\.fileClass), [.photo, .voice], "not the photo first, then the voice note")
        checks.equal(files.first?.attachedTo, captionID, "the photo does not name its caption")
        checks.isNil(files.last?.attachedTo, "the voice note names the caption")
        let rows = await phone.rows.filter { $0.direction == .outgoing }
        checks.equal(rows.map(\.kind), [.file, .text, .file], "the rows are not files, caption, voice note")
        checks.equal(order.all, ["photo.jpg", "text", "voice.ogg"], "the computer did not take the photo, its caption, then the voice note")
        try checks.done()
    }

    /// B5-F2. A batch with chosen ids is stored once: given again with the
    /// same ids, nothing more is stored or sent.
    func testBatchWithChosenIDsIsStoredOnce() async throws {
        var checks = Checks()
        try await paired()
        let ids = PhoneHost.BatchIDs(files: [UUID().uuidString], caption: UUID().uuidString, trailing: [])
        let first = try await phone.host.sendFiles([photo()], caption: "once", ids: ids)
        let again = try await phone.host.sendFiles([photo()], caption: "once", ids: ids)
        checks.equal(Set(first), Set(again))
        await checks.eventually("the computer has the file") {
            await self.phone.pass(seconds: 1)
            return self.world.act { _, assistant, _ in assistant.files.count == 1 }
        }
        for _ in 0..<3 { await phone.pass(seconds: 1) }
        checks.equal(world.act { _, assistant, _ in assistant.files.count }, 1, "the second call sent the file again")
        let outgoing = await phone.rows.filter { $0.direction == .outgoing }.count
        checks.equal(outgoing, 2, "the second call stored rows")
        try checks.done()
    }

    // MARK: The composer (`ChatFront.finishRecording`)

    private func done(_ front: ChatFront) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            front.onHost { _ in continuation.resume() }
        }
    }

    /// B5-F3. A voice note recorded with a file and a text in the composer:
    /// one send (the file, the text as its caption, then the voice note), and
    /// the composer is empty.
    func testRecordingWithFilesSendsThemTogether() async throws {
        var checks = Checks()
        let hop = ManualHop()
        let front = phone.front(hop)
        // (B5-S10's other half) before the host has said its state, the
        // front's snapshot is the empty default, and says so.
        checks.isFalse(front.hasReported, "the front reports a state the host never gave")
        try await paired()
        hop.run()
        checks.isTrue(front.hasReported)
        front.attach(photo())
        front.compose("this one or the other?")
        front.record(true)
        checks.isTrue(front.finishRecording(voice()))
        checks.equal(front.draftFiles.count, 0, "the files stayed in the composer")
        checks.equal(front.draft, "", "the text stayed in the composer")
        checks.isFalse(front.isRecording)
        await done(front)
        await checks.eventually("the computer has the photo, the caption and the voice note") {
            await self.phone.pass(seconds: 1)
            return self.world.act { _, assistant, _ in assistant.files.count == 2 && assistant.texts.contains("this one or the other?") }
        }
        let files = world.act { _, assistant, _ in assistant.files }
        checks.equal(files.map(\.fileClass), [.photo, .voice])
        checks.isNil(files.last?.attachedTo)
        try checks.done()
    }

    /// A voice note that waited in the composer goes after the files and
    /// their text, like one just recorded, whatever the order they came in.
    func testAKeptVoiceNoteIsSentAfterTheFilesAndTheirText() async throws {
        var checks = Checks()
        let hop = ManualHop()
        let front = phone.front(hop)
        try await paired()
        hop.run()
        front.attach(voice())
        front.attach(photo())
        front.compose("this one")
        front.sendDraft()
        checks.equal(front.draftFiles.count, 0)
        await done(front)
        await checks.eventually("the computer has the photo, the text and the voice note") {
            await self.phone.pass(seconds: 1)
            return self.world.act { _, assistant, _ in assistant.files.count == 2 && assistant.texts.contains("this one") }
        }
        let files = world.act { _, assistant, _ in assistant.files }
        checks.equal(files.map(\.fileClass), [.photo, .voice])
        checks.isNil(files.last?.attachedTo)
        try checks.done()
    }

    /// B5-F4. "Send the voice note alone": the voice note goes, the file and
    /// the text stay in the composer. A file too large at full quality
    /// without "Send compressed" (the view asks first): the same.
    func testVoiceNoteAloneLeavesTheFilesInTheComposer() async throws {
        var checks = Checks()
        let hop = ManualHop()
        let front = phone.front(hop)
        try await paired()
        hop.run()
        front.attach(photo())
        front.compose("later")
        front.record(true)
        checks.isTrue(front.finishRecording(voice(), voiceOnly: true))
        checks.equal(front.draftFiles.count, 1, "the file left with the voice note")
        checks.equal(front.draft, "later")
        await done(front)
        await checks.eventually("the computer has the voice note alone") {
            await self.phone.pass(seconds: 1)
            return self.world.act { _, assistant, _ in assistant.files.count == 1 }
        }
        checks.equal(world.act { _, assistant, _ in assistant.files.first?.fileClass }, .voice)
        checks.isTrue(world.act { _, assistant, _ in assistant.texts.isEmpty }, "the text was sent")

        // Full quality on: the photo kept above fits at full quality, a second
        // one's original is over 50 MB; no "Send compressed": the voice note
        // goes alone and BOTH files stay (none leaves without the user's answer).
        var big = photo()
        big.original = .tooLarge(BlossomClient.maximumFileBytes + 1)
        front.attach(big)
        front.setFullQuality(true)
        front.record(true)
        checks.isTrue(front.finishRecording(voice()))
        checks.equal(front.draftFiles.count, 2, "a file left without the user's answer about the one too large at full quality")
        await done(front)
        await checks.eventually("the second voice note went alone") {
            await self.phone.pass(seconds: 1)
            return self.world.act { _, assistant, _ in assistant.files.count == 2 }
        }
        checks.equal(world.act { _, assistant, _ in assistant.files.map(\.fileClass) }, [.voice, .voice])
        try checks.done()
    }

    /// B5-F5 (Codex round 1, finding 4). The voice note's row cannot be
    /// stored (after the photo's and the caption's): nothing reaches the
    /// computer, and no row of the batch stays "Sending…": the photo's and
    /// the caption's say "not sent".
    func testFailedVoiceRowLeavesNoRowSending() async throws {
        var checks = Checks()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("b5f5-\(UUID().uuidString)", isDirectory: true)
        try? DurableFile.prepareDirectory(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SliceFiveRoundOneTests.NthAddFails(url: directory.appendingPathComponent("chat.sqlite"))
        var configuration = PhoneHost.Configuration()
        configuration.files = FileConfiguration(blossom: .loopback, hosts: [host.base], vault: MemoryFileVault(), ledger: MemoryUploadLedger())
        configuration.deviceName = "Test iPhone"
        configuration.runsTicker = false
        let custom = PhoneHost(
            keys: MemoryKeyStore(), storage: MemoryLinkStorage(disk: MemoryDisk()), chat: store, factory: world.factory, clock: world.clock,
            configuration: configuration) { _ in }
        await custom.start()
        try await custom.pair(payload: try world.offer())
        await checks.eventually("paired and reconciled") {
            let snapshot = await custom.snapshot()
            return snapshot.phase == .paired && snapshot.reconciled
        }
        store.failAddNumber = store.adds + 3  // the photo's and the caption's rows are stored, the voice note's is not
        let threw = (try? await custom.sendFiles([photo()], caption: "with a voice note", trailing: [voice()])) == nil
        checks.isTrue(threw, "the failed voice row was not reported")
        for _ in 0..<5 {
            world.clock.advance(seconds: 1)
            await custom.tick()
            world.tickAssistants()
            await custom.tick()
        }
        let rows = await custom.currentRows().filter { $0.direction == .outgoing }
        checks.equal(rows.count, 2, "not the photo's and the caption's rows")
        checks.isFalse(rows.contains { $0.state == .draft || $0.state == .queued }, "a row stays \"Sending…\": \(rows.map(\.state))")
        checks.isTrue(rows.allSatisfy { $0.state == .refused && $0.code == ChatRow.unsent }, "not every stored row says \"not sent\"")
        checks.isTrue(world.act { _, assistant, _ in assistant.files.isEmpty && assistant.texts.isEmpty }, "part of the failed batch reached the computer")
        await custom.stop()
        try checks.done()
    }

    /// B5-F6 (Codex round 2, finding 6). A text or a batch handed to the host's
    /// queue counts as waiting until the host has taken it (its rows are then
    /// in the report), not only once a report says so.
    func testASendCountsUntilTheHostHasTakenIt() async throws {
        var checks = Checks()
        let hop = ManualHop()
        let front = phone.front(hop)
        try await paired()
        hop.run()
        front.attach(photo())
        front.compose("counted")
        let files = front.draftFiles.map(\.id)
        var answers: [Bool] = []
        front.onFilesAnswered = { ids, taken in if ids == files { answers.append(taken) } }
        front.sendDraft()
        checks.equal(front.sendsInFlight, 1, "a batch handed to the host's queue was not counted")
        checks.equal(front.filesLeaving, Set(files), "a file on its way could be offered again")
        checks.equal(answers.count, 0, "a file was let go before the chat had it")
        await done(front)
        hop.run()
        checks.equal(front.sendsInFlight, 0, "a batch the host took is still counted")
        checks.isTrue(front.filesLeaving.isEmpty)
        checks.equal(answers, [true])
        try checks.done()
    }

    /// The assistant was deleted on its computer. What was in the composer is
    /// "Not sent" in the chat, also after the connection ended, and nothing
    /// of it reaches the computer. If it can't be stored, it stays.
    func testADeletedAssistantsDraftStaysInItsChatAsNotSent() async throws {
        var checks = Checks()
        let hop = ManualHop()
        let front = phone.front(hop)
        try await paired()
        hop.run()
        let none = await front.keepDraft()
        checks.isTrue(none, "an empty composer can't be stored")
        let files = [photo(), voice()]
        files.forEach(front.attach)
        front.compose("half a sentence")
        await phone.host.stop()
        let failed = await front.keepDraft()
        checks.isFalse(failed)
        checks.equal(front.draft, "half a sentence", "the draft is gone")
        checks.equal(front.draftFiles.map(\.id), files.map(\.id), "the files are gone")
        try checks.done()
    }

    func testAStoredDraftIsNeverSent() async throws {
        var checks = Checks()
        let hop = ManualHop()
        let front = phone.front(hop)
        try await paired()
        hop.run()
        front.attach(photo())
        front.compose("half a sentence")
        let assistant = try XCTUnwrap(front.scope?.assistant), device = try XCTUnwrap(front.scope?.device)
        let kept = await front.keepDraft()
        checks.isTrue(kept)
        checks.equal(front.draft, "")
        checks.isTrue(front.draftFiles.isEmpty)
        for _ in 0..<5 {
            world.clock.advance(seconds: 1)
            await phone.host.tick()
            world.tickAssistants()
        }
        let ended = await phone.host.forget(expected: assistant, device: device)
        checks.isTrue(ended == .ended)
        await checks.eventually("the chat without a connection") { self.phone.kept.count == 2 }
        checks.equal(phone.kept.map(\.kind), [.file, .text])
        checks.equal(phone.kept.last?.text, "half a sentence")
        checks.isTrue(phone.kept.allSatisfy { front.archivedMark(of: $0) == .unsent }, "it doesn't say \"Not sent\"")
        checks.isTrue(world.act { _, assistant, _ in assistant.files.isEmpty && assistant.texts.isEmpty }, "the draft reached the computer")
        try checks.done()
    }

    /// Files the host did not take are said to be so: a kept voice note among
    /// them is offered again.
    func testFilesNotTakenAreAnswered() async throws {
        var checks = Checks()
        let hop = ManualHop()
        let front = phone.front(hop)
        try await paired()
        hop.run()
        var answers: [Bool] = []
        front.onFilesAnswered = { answers.append($1) }
        var empty = voice()
        empty.bytes = []
        front.sendFiles([empty], caption: "", scope: try XCTUnwrap(front.scope))
        checks.equal(front.filesLeaving, [empty.id])
        await done(front)
        hop.run()
        checks.equal(answers, [false])
        checks.isTrue(front.filesLeaving.isEmpty)
        try checks.done()
    }

    /// B5-H7 (Codex round 2, finding 6). The close is for one departure: before
    /// that departure has reached the host it does nothing (the ordered one
    /// does it), after the return it does nothing, and a close for an earlier
    /// departure does nothing once the app left again.
    func testTheCloseIsForItsOwnDeparture() async throws {
        var checks = Checks()
        try await paired()
        let early = await phone.host.restConnections(departure: 1)
        checks.isFalse(early, "a close acted before its departure reached the host")
        await phone.host.background()
        let first = await phone.host.restConnections(departure: 1)
        checks.isTrue(first)
        let up = await phone.snapshot.relaysUp
        checks.equal(up, 0, "the close closed nothing")
        await phone.host.foreground()
        let late = await phone.host.restConnections(departure: 1)
        checks.isFalse(late, "a late close acted after the return")
        await phone.host.background()
        let stale = await phone.host.restConnections(departure: 1)
        checks.isFalse(stale, "a close for the earlier departure acted on the next one")
        let second = await phone.host.restConnections(departure: 2)
        checks.isTrue(second)
        try checks.done()
    }

    /// A question of the system (Face ID, a permission) and a look at Control
    /// Center make the app inactive, not more. The session stays, and with it
    /// what is being confirmed on it. Only a return from behind opens one.
    func testAShortLookAwayKeepsTheSession() async throws {
        var checks = Checks()
        try await paired()
        let sessions = await phone.snapshot.sessions
        await phone.host.foreground()
        var snapshot = await phone.snapshot
        checks.equal(snapshot.sessions, sessions, "a new session was opened although the app was never behind")
        checks.isTrue(snapshot.reconciled, "the open session was given up")
        await phone.host.background()
        await phone.host.foreground()
        snapshot = await phone.snapshot
        checks.equal(snapshot.sessions, sessions + 1, "a return from behind opened no session")
        await checks.eventually("reconciled again") { await self.phone.snapshot.reconciled }
        await phone.host.foreground()
        snapshot = await phone.snapshot
        checks.equal(snapshot.sessions, sessions + 1, "the return before counted for the look away after it")
        try checks.done()
    }

    /// The network was away and is back after a short look away, such as at
    /// Control Center: the relay is dialled at once, not when its wait ends.
    func testAShortLookAwayDialsAWaitingRelay() async throws {
        var checks = Checks()
        try await paired()
        let sessions = await phone.snapshot.sessions
        world.setOffline(true)
        world.dropConnections()
        for _ in 0..<20 { await phone.pass(seconds: 6) }
        world.setOffline(false)
        let opened = world.everOpened
        await phone.pass(seconds: 1)
        world.settle()
        checks.equal(world.everOpened, opened, "the relay does not wait: the test shows nothing")
        await phone.host.foreground()
        await checks.eventually("connected and reconciled, with no time passing") {
            await self.phone.host.tick()
            return await self.phone.snapshot.reconciled
        }
        let after = await phone.snapshot.sessions
        checks.equal(after, sessions + 1)
        try checks.done()
    }

    /// B5-H8 (Codex round 3, finding 6). The app goes behind twice with no
    /// return between: the same departure, and its close still acts.
    func testASecondDepartureWithoutAReturnKeepsTheClose() async throws {
        var checks = Checks()
        try await paired()
        await phone.host.background()
        await phone.host.background()
        let closed = await phone.host.restConnections(departure: 1)
        checks.isTrue(closed, "the close for the departure was lost to a repeated one")
        try checks.done()
    }

    /// B5-F7 (Codex round 3, finding 6). A text in the link that no relay has
    /// taken (its publish withdrawn when the connection went: nothing waits at
    /// the relays) is still on its way: the extra time behind waits for it.
    func testATextNoRelayTookIsAwaitingRelay() async throws {
        var checks = Checks()
        let hop = ManualHop()
        let front = phone.front(hop)
        try await paired()
        hop.run()
        await checks.eventually("the pairing's publishes are done") { await self.phone.snapshot.waitingPublishes == 0 }
        world.act { room, _, _ in room.relay.faults.ignoreNext = 1 }
        front.compose("no relay has it yet")
        front.sendDraft()
        await done(front)
        await checks.eventually("the relay threw the text's wrap away") { self.world.act { room, _, _ in room.relay.faults.ignoreNext } == 0 }
        world.setOffline(true)
        world.dropConnections()
        await checks.eventually("offline") { await self.phone.snapshot.relaysUp == 0 }
        let waiting = await phone.snapshot.waitingPublishes
        hop.run()
        checks.equal(waiting, 0, "the test's text still waits at the relays")
        checks.isTrue(front.awaitingRelay, "a text no relay took is not counted as on its way")
        world.setOffline(false)
        await checks.eventually("the assistant took the text") {
            await self.phone.pass(seconds: 3)
            return self.world.texts == ["no relay has it yet"]
        }
        await checks.eventually("a relay took it") {
            await self.phone.pass(seconds: 1)
            hop.run()
            return !front.awaitingRelay
        }
        try checks.done()
    }

    /// B5-F8 (the coordinator's request). A resend handed to the host's queue
    /// counts as waiting until the host has taken it: the extra time behind
    /// stays open for it.
    func testAResendCountsUntilTheHostHasTakenIt() async throws {
        var checks = Checks()
        let hop = ManualHop()
        let front = phone.front(hop)
        try await paired()
        hop.run()
        front.retry(UUID())
        checks.equal(front.sendsInFlight, 1, "a resend handed to the host's queue was not counted")
        await done(front)
        hop.run()
        checks.equal(front.sendsInFlight, 0, "a resend the host took is still counted")
        try checks.done()
    }
}
