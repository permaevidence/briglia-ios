import BrigliaLink
import XCTest

/// What the accepted S6 library (the snapshot of `a33f579d`) asks of the
/// app's host, against the assistant's end of BrigliaLink through a relay
/// in memory.
///
/// The computer takes a request to be paired before the phone has the
/// answer. When that answer is lost, the computer has a phone that is
/// still asking, and its owner can remove it there, plainly or with erase.
/// Since `a33f579d` the phone's link takes that farewell
///
/// - while it still asks (phase `pairing`), and
/// - after the app was ended with the request unanswered (phase `unpaired`,
///   the link's file still names the assistant: "a request that was left
///   over"), in which phase the link itself transmits nothing.
///
/// The host must then: leave "connecting…" and say why; keep the chat of
/// an earlier pairing with that assistant readable after a plain removal
/// and erase it after "remove and erase"; do the erase also when the save
/// that recorded it reported a failure and handed back no effect; keep
/// listening for a request that was left over for as long as that can
/// change anything on the phone; and never ask the relays to forget a
/// farewell that was not taken in the phase in which nobody says it again.
final class PendingRemovalTests: XCTestCase {
    private var world: TestWorld!
    private var phone: TestPhone!

    override func setUp() async throws {
        world = TestWorld(clock: ManualClock())
        phone = TestPhone(world: world)
    }

    override func tearDown() async throws {
        await phone.host.stop()
        phone = nil
        world = nil
    }

    // MARK: Helpers

    private var bree: String { world.act { _, assistant, _ in assistant.publicKey.hex } }

    private func stored(_ assistant: String) -> [ChatRow] {
        guard case .value(let rows) = phone.chat.rows(of: assistant) else {
            XCTFail("the chat cannot be read")
            return []
        }
        return rows
    }

    private func done(_ front: ChatFront) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            front.onHost { _ in continuation.resume() }
        }
    }

    /// What the link's file says is owed, and which assistant it names.
    private var file: LinkFileProbe.Contents? { LinkFileProbe.read(phone.disk.load(.app)) }

    /// Wraps the relay holds for the phone's key of this moment.
    private func wrapsForThePhone() -> Int {
        guard let key = phone.keys.current?.publicKey.hex else { return 0 }
        return world.act { room, _, _ in
            room.relay.storedEvents.filter { event in event.tags.contains { $0.count >= 2 && $0[0] == "p" && LinkText.same($0[1], key) } }.count
        }
    }

    /// A phone that was paired with Bree, has a chat of that pairing, and
    /// was removed on the computer plainly: the chat stays on the phone.
    private func aChatKeptOfAnEarlierPairing() async throws {
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("paired and reconciled") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        try world.act { _, assistant, now in try assistant.post("of the first pairing", now: now) }
        await until("shown") { await self.phone.rows.count == 1 }
        let device = try XCTUnwrap(world.device?.key)
        try world.act { _, assistant, now in try assistant.unpair(device, now: now) }
        await until("removed") { await self.phone.snapshot.phase == .unpaired }
        XCTAssertEqual(stored(bree).map(\.text), ["of the first pairing"])
        // The connection of that pairing has closed.
        await phone.pass(seconds: 11)
        await until("no connection") { self.world.connections == 0 }
    }

    /// The phone asks to be paired again while the computer is off: the
    /// request is at the relay, the phone says "connecting…".
    private func askingWhileTheComputerIsOff() async throws -> LinkPublicKey {
        // (The relay forgets what it stored of earlier pairings: a computer
        // that starts again reads everything the relay still has for it,
        // and what it has to say about an older key is not this test's.)
        world.act { room, assistant, _ in
            assistant.stop()
            room.relay.forgetEverything()
        }
        let before = world.act { room, _, _ in room.relay.storedCount }
        try await phone.host.pair(payload: try world.offer())
        let device = try XCTUnwrap(phone.keys.current?.publicKey)
        await until("the request is at the relay") { self.world.act { room, _, _ in room.relay.storedCount } == before + 1 }
        let snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .pairing)
        return device
    }

    /// The computer comes on and takes the request; its answer is lost on
    /// the way (the relay says OK to it and throws it away). The computer
    /// has the phone; the phone still asks.
    private func theComputerTakesTheRequestAndItsAnswerIsLost(_ device: LinkPublicKey) async {
        world.act { room, assistant, now in
            room.relay.faults.loseNext = 1
            assistant.start(now: now)
        }
        let has = world.act { _, assistant, _ in assistant.devices.contains { LinkText.same($0.key.hex, device.hex) } }
        XCTAssertTrue(has, "the test's computer did not take the request")
        XCTAssertEqual(world.act { room, _, _ in room.relay.faults.loseNext }, 0, "the test's relay lost nothing")
        await never("the answer reached the phone") { await self.phone.snapshot.phase != .pairing }
    }

    /// The app is ended while it says "connecting…"; then the computer
    /// comes on, takes the request and answers. The answer waits at the
    /// relay; the phone's file names the assistant and no pairing.
    private func theAppEndsAndTheComputerTakesTheRequest(_ device: LinkPublicKey) async {
        await phone.replaceHostWithoutStarting()
        world.act { _, assistant, now in assistant.start(now: now) }
        let has = world.act { _, assistant, _ in assistant.devices.contains { LinkText.same($0.key.hex, device.hex) } }
        XCTAssertTrue(has, "the test's computer did not take the request")
        XCTAssertEqual(file?.assistant.map { LinkText.same($0, bree) }, true)
        XCTAssertEqual(file?.paired, false)
    }

    // MARK: While the phone still asks

    /// "Remove and erase" on the computer for a phone that still asks: the
    /// request ends, the screen is told why, and the chat the phone kept
    /// of an earlier pairing with that assistant is erased (and the erase
    /// is confirmed to the link only then).
    func testRemoveAndEraseWhileThePhoneStillAsksEndsTheRequestSaysSoAndErasesTheEarlierChat() async throws {
        try await aChatKeptOfAnEarlierPairing()
        let device = try await askingWhileTheComputerIsOff()
        await theComputerTakesTheRequestAndItsAnswerIsLost(device)
        let hop = ManualHop()
        let front = phone.front(hop)
        var snapshot = await phone.snapshot
        XCTAssertNil(snapshot.removedWhilePairing)
        XCTAssertEqual(snapshot.known.map(\.assistant), [bree])

        try world.act { _, assistant, now in try assistant.unpair(device, erase: true, now: now) }
        await until("the request ended and the chat is erased") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .unpaired && snapshot.assistant == nil && !snapshot.mustErase
        }
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.removedWhilePairing, "Bree", "the screen that says \"connecting…\" is not told that the phone was removed")
        XCTAssertNil(snapshot.pairingExpires)
        XCTAssertTrue(stored(bree).isEmpty, "the chat of the earlier pairing is left after \"remove and erase\"")
        XCTAssertTrue(snapshot.known.isEmpty)
        XCTAssertEqual(file?.duties, [], "the erase is still owed in the link's file")
        XCTAssertNil(file?.assistant)
        hop.run()
        XCTAssertEqual(front.removal, "Bree")

        // The user has seen it.
        front.acknowledgeRemoval()
        await done(front)
        hop.run()
        XCTAssertNil(front.removal)
        snapshot = await phone.snapshot
        XCTAssertNil(snapshot.removedWhilePairing)

        // The connection of the request closes; nothing is asked again.
        await phone.pass(seconds: 11)
        await until("no connection") { self.world.connections == 0 }
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
        XCTAssertTrue(world.act { _, assistant, _ in assistant.devices.isEmpty })
    }

    /// The same with a plain removal: the request ends, the screen is told
    /// why, and the chat of the earlier pairing stays, read-only. Another
    /// code then pairs as ever, and what was said is over.
    func testPlainRemovalWhileThePhoneStillAsksEndsTheRequestSaysSoAndKeepsTheEarlierChat() async throws {
        try await aChatKeptOfAnEarlierPairing()
        let device = try await askingWhileTheComputerIsOff()
        await theComputerTakesTheRequestAndItsAnswerIsLost(device)

        try world.act { _, assistant, now in try assistant.unpair(device, now: now) }
        await until("the request ended") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .unpaired && snapshot.assistant == nil
        }
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.removedWhilePairing, "Bree")
        XCTAssertFalse(snapshot.mustErase)
        XCTAssertEqual(stored(bree).map(\.text), ["of the first pairing"], "a plain removal erased the chat of the earlier pairing")
        XCTAssertEqual(snapshot.known.map(\.assistant), [bree])
        XCTAssertEqual(phone.kept.map(\.text), ["of the first pairing"])
        XCTAssertNil(snapshot.scope, "there is a chat to type in after the removal")
        do {
            try await phone.host.say("typed after the removal")
            XCTFail("a text was taken with no pairing")
        } catch {
            XCTAssertEqual(error as? PhoneHost.Refusal, .notReady)
        }

        // Another code.
        try await phone.host.pair(payload: try world.offer())
        snapshot = await phone.snapshot
        XCTAssertNil(snapshot.removedWhilePairing, "what was said about the request before is still said while another is made")
        await until("paired and reconciled") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        XCTAssertNotEqual(phone.keys.current?.publicKey.hex, device.hex, "the new pairing has the key of the request that was removed")
        XCTAssertEqual(phone.kept.map(\.text), ["of the first pairing"])
    }

    /// The phone's save of that farewell reports a failure. When the file
    /// was replaced all the same, the link hands back no effect at all:
    /// the host still says that the phone was removed, and still erases
    /// what the file says is owed. When the file is as it was, the phone
    /// goes on asking and is told again at its next repeat.
    func testFarewellWhoseSaveReportsAFailureIsStillSaidAndItsEraseIsStillDone() async throws {
        for took in [true, false] {
            if !took {
                await phone.host.stop()
                world = TestWorld(clock: ManualClock())
                phone = TestPhone(world: world)
            }
            try await aChatKeptOfAnEarlierPairing()
            let device = try await askingWhileTheComputerIsOff()
            await theComputerTakesTheRequestAndItsAnswerIsLost(device)

            phone.disk.failNextSaves(1, afterWriting: took)
            let saves = phone.disk.saves
            try world.act { _, assistant, now in try assistant.unpair(device, erase: true, now: now) }
            if took {
                await until("the request ended and the chat is erased (the save took effect)") {
                    let snapshot = await self.phone.snapshot
                    return snapshot.phase == .unpaired && snapshot.assistant == nil && !snapshot.mustErase
                }
                XCTAssertGreaterThan(phone.disk.saves, saves, "the test's save did not replace the file")
            } else {
                // Nothing changed: the phone still asks. (The farewell was
                // handed to the link: one more wrap was taken from the relay.)
                await never("the request ended although the file is as it was") { await self.phone.snapshot.phase != .pairing }
                XCTAssertEqual(stored(bree).map(\.text), ["of the first pairing"])
                var snapshot = await phone.snapshot
                XCTAssertNil(snapshot.removedWhilePairing)
                // Its repeat is heard by the computer as a removed key, and
                // answered with the farewell again.
                await until("told again, the request ended and the chat is erased", timeout: 20) {
                    await self.phone.pass(seconds: 16)
                    let snapshot = await self.phone.snapshot
                    return snapshot.phase == .unpaired && snapshot.assistant == nil && !snapshot.mustErase
                }
                snapshot = await phone.snapshot
                XCTAssertEqual(snapshot.phase, .unpaired)
            }
            let snapshot = await phone.snapshot
            XCTAssertEqual(snapshot.removedWhilePairing, "Bree", "took effect: \(took)")
            XCTAssertTrue(stored(bree).isEmpty, "the erase the file owed was not done (took effect: \(took))")
            XCTAssertEqual(file?.duties, [], "took effect: \(took)")
            XCTAssertTrue(snapshot.known.isEmpty)
        }
    }

    // MARK: After the app was ended with the request unanswered

    /// The app was ended while it said "connecting…". The computer took
    /// the request, and its owner removed the phone with erase. The next
    /// run of the app is not paired and asks for nothing; it listens under
    /// the request's key because it keeps a chat of that assistant, drops
    /// the answer that is too late, takes the farewell, erases the chat
    /// and stops listening. Nothing is said on the screen: it does not say
    /// "connecting…".
    func testRemoveAndEraseReachesAChatKeptWhileARequestWasLeftOverByTheAppEnding() async throws {
        try await aChatKeptOfAnEarlierPairing()
        let device = try await askingWhileTheComputerIsOff()
        await theAppEndsAndTheComputerTakesTheRequest(device)
        try world.act { _, assistant, now in try assistant.unpair(device, erase: true, now: now) }
        XCTAssertEqual(wrapsForThePhone(), 2, "the test's relay does not hold the late answer and the farewell")

        await phone.host.start()
        await until("the farewell was taken and the chat is erased") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .unpaired && snapshot.assistant == nil && !snapshot.mustErase
        }
        var snapshot = await phone.snapshot
        XCTAssertTrue(stored(bree).isEmpty, "the chat of the earlier pairing is left after \"remove and erase\"")
        XCTAssertTrue(snapshot.known.isEmpty)
        XCTAssertEqual(file?.duties, [])
        XCTAssertNil(snapshot.removedWhilePairing, "a removal is said on a screen that does not say \"connecting…\"")
        XCTAssertEqual(phone.keys.current?.publicKey.hex, device.hex, "the key of the request was replaced before a new pairing")
        // The late answer paired nothing.
        XCTAssertEqual(snapshot.sessions, 0)

        // The connection closes, and the phone does not listen again.
        await phone.pass(seconds: 11)
        await until("no connection") { self.world.connections == 0 }
        let opened = world.everOpened
        await phone.pass(seconds: 61)
        XCTAssertEqual(world.everOpened, opened, "the phone connects again with nothing left over")
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
    }

    /// The same with a plain removal: the chat stays, the leftover ends,
    /// and the phone stops listening.
    func testPlainRemovalEndsARequestThatWasLeftOverAndKeepsTheChat() async throws {
        try await aChatKeptOfAnEarlierPairing()
        let device = try await askingWhileTheComputerIsOff()
        await theAppEndsAndTheComputerTakesTheRequest(device)
        await phone.host.start()
        // Not paired, the file names the assistant, and the phone listens.
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
        XCTAssertEqual(snapshot.assistant, bree)
        XCTAssertNil(snapshot.scope)
        await until("listening") { await self.phone.snapshot.relaysUp == 1 }
        // The answer that is too late is dropped; the phone stays unpaired.
        // (It is dealt with: the relay is asked to forget it.)
        await until("the late answer was dealt with") {
            await self.phone.pass(seconds: 3)
            return self.wrapsForThePhone() == 0
        }
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
        XCTAssertEqual(snapshot.assistant, bree)
        XCTAssertEqual(snapshot.sessions, 0)
        // It still listens later (ten minutes, in steps a connection's
        // own timing can follow).
        for _ in 0..<24 { await phone.pass(seconds: 25) }
        await until("still listening") { self.world.connections == 1 }
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.assistant, bree)

        try world.act { _, assistant, now in try assistant.unpair(device, now: now) }
        await until("the farewell was taken") { await self.phone.snapshot.assistant == nil }
        snapshot = await phone.snapshot
        XCTAssertFalse(snapshot.mustErase)
        XCTAssertNil(snapshot.removedWhilePairing)
        XCTAssertEqual(stored(bree).map(\.text), ["of the first pairing"])
        XCTAssertEqual(snapshot.known.map(\.assistant), [bree])
        await phone.pass(seconds: 11)
        await until("no connection") { self.world.connections == 0 }
    }

    /// A request that was left over on a phone that keeps nothing of that
    /// assistant: a farewell could change nothing on it, so the phone has
    /// no connection while it is not paired. And a phone that does keep a
    /// chat stops listening when the user deletes that chat.
    func testRequestLeftOverIsListenedForOnlyWhileAChatOfThatAssistantIsKept() async throws {
        await phone.host.start()
        var device = try await askingWhileTheComputerIsOff()
        await theAppEndsAndTheComputerTakesTheRequest(device)
        let opened = world.everOpened
        await phone.host.start()
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
        XCTAssertEqual(snapshot.assistant, bree)
        await phone.pass(seconds: 5)
        await phone.pass(seconds: 61)
        XCTAssertEqual(world.everOpened, opened, "a phone that is not paired and keeps no chat of that assistant connects to the relays")
        XCTAssertEqual(world.connections, 0)

        // Another phone: it keeps a chat, listens, and the chat is deleted.
        await phone.host.stop()
        world = TestWorld(clock: ManualClock())
        phone = TestPhone(world: world)
        try await aChatKeptOfAnEarlierPairing()
        device = try await askingWhileTheComputerIsOff()
        await theAppEndsAndTheComputerTakesTheRequest(device)
        await phone.host.start()
        await until("listening") { await self.phone.snapshot.relaysUp == 1 }
        try await phone.host.deleteChat(assistant: bree)
        await until("deleted") { self.stored(self.bree).isEmpty }
        await phone.pass(seconds: 11)
        await until("no connection") { self.world.connections == 0 }
        snapshot = await phone.snapshot
        XCTAssertTrue(snapshot.known.isEmpty)
        let after = world.everOpened
        await phone.pass(seconds: 61)
        XCTAssertEqual(world.everOpened, after, "the phone listens again for a chat it no longer keeps")
    }

    /// The farewell for a request that was left over cannot be written
    /// down (the link's file cannot be written, and is as it was). Nobody
    /// says it again in this phase: the phone transmits nothing, so the
    /// computer never hears its key. The wrap at the relay is all there
    /// is: the host does not ask the relay to forget it, asks for it again
    /// after a wait, and takes it then.
    func testFarewellForALeftoverThatCouldNotBeWrittenDownIsAskedForAgainAndNotForgottenAtTheRelay() async throws {
        try await aChatKeptOfAnEarlierPairing()
        let device = try await askingWhileTheComputerIsOff()
        await theAppEndsAndTheComputerTakesTheRequest(device)
        await phone.host.start()
        await until("the late answer was dealt with") {
            await self.phone.pass(seconds: 3)
            return self.wrapsForThePhone() == 0
        }

        // The next save of the link's file fails and writes nothing.
        phone.disk.failNextSaves(1)
        try world.act { _, assistant, now in try assistant.unpair(device, erase: true, now: now) }
        await until("the farewell was handed to the link and not taken: the phone stopped listening") { self.world.connections == 0 }
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.assistant, bree)
        XCTAssertFalse(snapshot.mustErase)
        XCTAssertEqual(stored(bree).map(\.text), ["of the first pairing"])
        await never("the relay was asked to forget a farewell that was not taken") { self.wrapsForThePhone() != 1 }

        // After the wait it asks the relay again, and takes it.
        await until("the farewell was taken and the chat is erased") {
            await self.phone.pass(seconds: 2)
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .unpaired && snapshot.assistant == nil && !snapshot.mustErase
        }
        snapshot = await phone.snapshot
        XCTAssertTrue(stored(bree).isEmpty)
        XCTAssertEqual(file?.duties, [])
    }

    // MARK: Forget

    /// Giving up a request to be paired (the user closed the screen that
    /// says "connecting…"), and forgetting one that an earlier run left
    /// over, is not "forget and delete the chat": it never erases the chat
    /// of an earlier pairing with that assistant, also in a build in which
    /// "forget" erases. (The library records that erase when it is asked
    /// for it with a request unanswered: the host does not ask.) Forgetting
    /// a pairing, in such a build, erases.
    func testGivingUpARequestNeverErasesTheChatOfAnEarlierPairingWhateverForgetDoesToAPairing() async throws {
        await phone.host.stop()
        phone = TestPhone(world: world, forgetErasesChat: true)
        try await aChatKeptOfAnEarlierPairing()

        // The request is given up while it is being made.
        _ = try await askingWhileTheComputerIsOff()
        var result = await phone.host.forget()
        XCTAssertEqual(result, .ended)
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
        XCTAssertFalse(snapshot.mustErase, "giving up a request owes the erase of the chat of an earlier pairing")
        XCTAssertEqual(file?.duties, [])
        XCTAssertEqual(stored(bree).map(\.text), ["of the first pairing"])
        XCTAssertNil(snapshot.removedWhilePairing, "the user's own giving up is said to be a removal on the computer")

        // A request that an earlier run left over is forgotten.
        _ = try await askingWhileTheComputerIsOff()
        await phone.restart()
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.assistant, bree)
        result = await phone.host.forget(expected: bree)
        XCTAssertEqual(result, .ended)
        snapshot = await phone.snapshot
        XCTAssertNil(snapshot.assistant)
        XCTAssertFalse(snapshot.mustErase, "forgetting a request that was left over owes the erase of the chat of an earlier pairing")
        XCTAssertEqual(stored(bree).map(\.text), ["of the first pairing"])
        XCTAssertEqual(snapshot.known.map(\.assistant), [bree])

        // A pairing that is forgotten, in this build: its chats go.
        world.act { _, assistant, now in assistant.start(now: now) }
        try await phone.host.pair(payload: try world.offer())
        await until("paired and reconciled") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        result = await phone.host.forget()
        XCTAssertEqual(result, .ended)
        await until("erased") { await !self.phone.snapshot.mustErase }
        XCTAssertTrue(stored(bree).isEmpty, "the test's build does not erase at \"forget\": it shows nothing about the request")
    }
}
