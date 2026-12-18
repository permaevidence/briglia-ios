import BrigliaLink
import XCTest

/// Codex's review of correction round 2 of the app's second slice
/// (2026-11-17, `ba4198d`): three findings, each written here against the
/// product as it was reviewed, and failing on it
/// (see the regression tests below). Each is the
/// finding's reproduction and the fix's check.
///
/// - **RR1** the list of deletions the user asked for is read, and a
///   later read of it fails: the chat the first read named is held all
///   the same (it was opened: only "some read worked" was kept);
/// - **RR2** the pairing learns a newer wipe generation while the chat's
///   store cannot be read: what the phone kept from before that wipe goes
///   from the screen at once (it stayed until a read worked);
/// - **RR3** the user closes the pairing screen and the save that gives
///   the request up fails: the give-up is tried again, and meanwhile the
///   request cannot become a pairing (it went on asking).
///
/// Everything here compiles against `ba4198d`'s calls.
final class SliceTwoRoundThreeTests: XCTestCase {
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
        guard case .value(let rows) = phone.chat.inner.rows(of: assistant) else {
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

    private func pairedAndReconciled() async {
        await until("paired and reconciled") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
    }

    /// A phone that was paired with Bree, has a chat of that pairing, and
    /// was removed on the computer plainly: the chat stays on the phone.
    private func aChatKeptOfAnEarlierPairing(_ text: String) async throws {
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        try world.act { _, assistant, now in try assistant.post(text, now: now) }
        await until("shown") { await self.phone.rows.count == 1 }
        let device = try XCTUnwrap(world.device?.key)
        try world.act { _, assistant, now in try assistant.unpair(device, now: now) }
        await until("removed") { await self.phone.snapshot.phase == .unpaired }
        XCTAssertEqual(stored(bree).map(\.text), [text])
        await phone.pass(seconds: 11)
        await until("no connection") { self.world.connections == 0 }
    }

    /// A save of the link's file that ends a request to be paired (the
    /// file named an assistant and no pairing; it would name none).
    private static func endsTheRequest(_ before: [UInt8]?, _ after: [UInt8]) -> Bool {
        guard let before, let old = LinkFileProbe.read(before), let new = LinkFileProbe.read(after) else { return false }
        return old.assistant != nil && !old.paired && new.assistant == nil
    }

    // MARK: RR1. The read that names a deletion holds its chat

    /// A request to delete Bree's chat is on the disk (an earlier run
    /// recorded it and could not erase the chat). The app starts; the
    /// first read of the list of deletions works, every one after it
    /// fails. The chat the first read named is not opened: nothing of it
    /// is shown or read, nothing is stored into it, there is no
    /// connection. When the list can be read again the chat is erased.
    /// (Found by Codex: the first read kept only "the list was read";
    /// the second read failed before the chat was held, and the chat was
    /// opened.)
    func testChatTheFirstReadOfTheDeletionsNamesIsHeldWhenTheNextReadFails() async throws {
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        try world.act { _, assistant, now in try assistant.post("the chat to delete", now: now) }
        await until("shown") { await self.phone.rows.count == 1 }
        let bree = self.bree

        // The app ends; the duty an earlier run recorded is on the disk.
        await phone.host.stop()
        try phone.chat.inner.owe(assistant: bree)
        let readsBefore = phone.chat.dutiesReads
        phone.chat.setDutiesReadable(reads: 1)
        await phone.restart()
        await phone.pass(seconds: 2)
        XCTAssertEqual(phone.chat.dutiesReads - readsBefore, 1, "the test's list was not read exactly once after the restart")
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .paired)
        XCTAssertFalse(snapshot.chatLoaded, "a chat whose deletion the list named is opened after a later read of the list failed")
        let rows = await phone.rows
        XCTAssertTrue(rows.isEmpty, "a chat whose deletion is owed is shown")
        XCTAssertEqual(world.connections, 0, "there is a connection into a chat whose deletion is owed")
        try world.act { _, assistant, now in try assistant.post("said while the deletion is owed", now: now) }
        await phone.pass(seconds: 2)
        await never("an entry was stored in a chat whose deletion is owed") {
            self.stored(bree).contains { $0.text == "said while the deletion is owed" }
        }

        // The list can be read again: the chat is erased, then read (empty).
        phone.chat.setDutiesUnreadable(false)
        await until("erased, and the chat is read again") {
            await self.phone.pass(seconds: 2)
            let snapshot = await self.phone.snapshot
            return snapshot.chatLoaded && !self.stored(bree).contains { $0.text == "the chat to delete" }
        }
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .paired)
    }

    // MARK: RR2. A newer wipe generation withdraws what is from before it

    /// The phone keeps Bree's chat of an earlier pairing (shown). The
    /// computer is wiped while the phone is not paired; the phone asks to
    /// be paired again while the computer is off (the kept chat is still
    /// shown: nothing tells the phone of the wipe yet). Then the chat's
    /// store cannot be read, and the computer answers: the new pairing is
    /// of a later wipe generation. What the phone kept from before that
    /// wipe goes from the screen at once: from what the host reports and
    /// from what the interface shows, whether the duty to erase it could
    /// be recorded or not. (Found by Codex: it went only after a read of
    /// the store, which could not be done.)
    func testWhatIsFromBeforeAWipeGoesFromTheScreenWhenTheNewerGenerationIsLearnedWhileTheStoreCannotBeRead() async throws {
        for dutyRecorded in [true, false] {
            if !dutyRecorded {
                await phone.host.stop()
                world = TestWorld(clock: ManualClock())
                phone = TestPhone(world: world)
            }
            try await aChatKeptOfAnEarlierPairing("from before the wipe")
            let bree = self.bree
            let hop = ManualHop()
            let front = phone.front(hop)
            try world.act { _, assistant, now in try assistant.wipe(now: now) }
            world.act { room, assistant, _ in
                assistant.stop()
                room.relay.forgetEverything()
            }
            try await phone.host.pair(payload: try world.offer())
            await phone.pass(seconds: 1)
            var snapshot = await phone.snapshot
            XCTAssertEqual(snapshot.phase, .pairing)
            XCTAssertEqual(phone.kept.map(\.text), ["from before the wipe"], "the test's kept chat is not shown while the phone asks")
            hop.run()
            XCTAssertEqual(front.display(for: bree).kept.map(\.text), ["from before the wipe"], "the test's interface does not show the kept chat")

            phone.chat.setUnreadable(true)
            if !dutyRecorded { phone.chat.failNextOwePurges(1_000) }
            world.act { _, assistant, now in assistant.start(now: now) }
            await until("paired (the computer answered)") { await self.phone.snapshot.phase == .paired }
            await phone.pass(seconds: 2)
            snapshot = await phone.snapshot
            XCTAssertEqual(snapshot.phase, .paired)
            XCTAssertGreaterThan(snapshot.scope?.wipe ?? 0, 0, "the test's wipe did not reach the new pairing")
            XCTAssertTrue(
                phone.kept.allSatisfy { $0.scope.wipe >= snapshot.scope?.wipe ?? 0 },
                "what is from before a wipe is still reported for the screen (duty recorded: \(dutyRecorded))")
            hop.run()
            XCTAssertTrue(
                front.display(for: bree).kept.isEmpty,
                "what is from before a wipe is still shown (duty recorded: \(dutyRecorded))")
            XCTAssertEqual(stored(bree).map(\.text), ["from before the wipe"], "the test's store was not unreadable: it was erased")

            // The store can be read again: it is erased, and stays unseen.
            phone.chat.setUnreadable(false)
            phone.chat.failNextOwePurges(0)
            await until("what is from before the wipe is erased") {
                await self.phone.pass(seconds: 2)
                return self.stored(bree).allSatisfy { $0.text != "from before the wipe" }
            }
            hop.run()
            XCTAssertTrue(front.display(for: bree).kept.isEmpty)
        }
    }

    /// The interface on its own: a report in which the pairing of this
    /// moment is of wipe generation 1 and the kept rows of the same
    /// assistant are of generation 0. Those rows are never shown,
    /// whatever the host reported. (Rows of another assistant, and of
    /// the same generation, are.)
    func testInterfaceNeverShowsAKeptRowFromBeforeTheWipeOfThePairingOfThisMoment() throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        let assistant = String(repeating: "a", count: 64)
        let live = ChatScope(assistant: assistant, device: String(repeating: "1", count: 64), wipe: 1)
        func row(_ text: String, wipe: Int64, device: String) -> ChatRow {
            ChatRow(
                localID: UUID().uuidString, scope: ChatScope(assistant: assistant, device: String(repeating: device, count: 64), wipe: wipe),
                direction: .incoming, number: 1, itemID: "x", role: "assistant", kind: .text, text: text, sentAt: 1, state: .shown, code: nil)
        }
        let shelf = ChatShelf(
            assistant: assistant, name: "Bree", connected: true,
            rows: [row("from before the wipe", wipe: 0, device: "2"), row("after the wipe", wipe: 1, device: "3")])
        var snapshot = PhoneHost.Snapshot()
        snapshot.phase = .paired
        snapshot.assistant = assistant
        snapshot.scope = live
        phone.recorder.take(.state(snapshot, chat: PhoneHost.ChatReport(scope: live, rows: [], relayed: [], shelf: shelf)))
        hop.run()
        XCTAssertEqual(front.display(for: assistant).kept.map(\.text), ["after the wipe"], "a kept row from before the wipe is shown")
        XCTAssertEqual(front.shelf?.rows.map(\.text), ["after the wipe"], "a kept row from before the wipe is in the shelf the screens read")
    }

    // MARK: RR3. A give-up whose save failed is not dropped

    /// The host made the request (the interface has not heard of it yet);
    /// the screen is closed, and the save that gives the request up fails
    /// once. The request is given up all the same, a moment later.
    /// (Found by Codex: one try, its outcome dropped; the request went on
    /// asking.)
    func testClosingTheScreenGivesUpTheRequestAlsoWhenTheFirstSaveFails() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        await phone.host.start()
        world.act { _, assistant, _ in assistant.stop() }
        let ticket = PairingTicket()
        front.pair(code: try world.offer(), ticket: ticket) { _ in }
        await done(front)
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .pairing)
        XCTAssertEqual(ticket.device, phone.keys.current?.publicKey.hex)

        phone.disk.failNextSaves(1)
        let savesBefore = phone.disk.saves
        front.cancel(ticket)
        await done(front)
        XCTAssertEqual(phone.disk.saves, savesBefore, "the test's first give-up was saved")
        await until("the request is given up once the save works") {
            await self.phone.pass(seconds: 2)
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .unpaired && snapshot.assistant == nil
        }
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired, "a request whose screen was closed is still being made")
        XCTAssertNil(snapshot.assistant)
    }

    /// The same, and the give-up cannot be saved for a while; the
    /// computer comes on meanwhile and answers the request. The request
    /// the user gave up never becomes a pairing; when the save works it
    /// ends.
    func testRequestWhoseGiveUpCouldNotBeSavedYetDoesNotBecomeAPairing() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        await phone.host.start()
        world.act { _, assistant, _ in assistant.stop() }
        let ticket = PairingTicket()
        front.pair(code: try world.offer(), ticket: ticket) { _ in }
        await done(front)
        let device = try XCTUnwrap(ticket.device)
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .pairing)

        phone.disk.failSaves(where: SliceTwoRoundThreeTests.endsTheRequest)
        front.cancel(ticket)
        await done(front)
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .pairing, "the test's give-up was saved")

        world.act { _, assistant, now in assistant.start(now: now) }
        for _ in 0 ..< 10 { await phone.pass(seconds: 3) }
        let taken = world.act { _, assistant, _ in assistant.devices.contains { LinkText.same($0.key.hex, device) } }
        snapshot = await phone.snapshot
        XCTAssertNotEqual(snapshot.phase, .paired, "a request the user gave up became a pairing (the computer took it: \(taken))")

        phone.disk.failSaves(where: nil)
        await until("the request ends once its give-up can be saved") {
            await self.phone.pass(seconds: 3)
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .unpaired && snapshot.assistant == nil
        }
        await phone.pass(seconds: 3)
        snapshot = await phone.snapshot
        XCTAssertNotEqual(snapshot.phase, .paired)
    }
}
