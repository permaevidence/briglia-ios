import BrigliaLink
import XCTest

/// Checks of the correction round after Codex's review of the first wiring
/// slice (2026-11-16, findings R1 to R7 and their siblings). Each has a
/// planted bug in `tools/break-test.py`.
final class CorrectionTests: XCTestCase {
    private var world: TestWorld!
    private var phone: TestPhone!

    override func setUp() async throws {
        world = TestWorld(clock: ManualClock())
        phone = TestPhone(world: world)
    }

    override func tearDown() async throws {
        world.clock.release()
        await phone.host.stop()
        phone = nil
        world = nil
    }

    // MARK: Helpers

    private func pair() async throws {
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
    }

    private func pairedAndReconciled() async {
        await until("paired and reconciled") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
    }

    private func scope() async throws -> ChatScope {
        let snapshot = await phone.snapshot
        return try XCTUnwrap(snapshot.scope)
    }

    private var assistant: String { world.act { _, assistant, _ in assistant.publicKey.hex } }
    private func outgoing(_ rows: [ChatRow]) -> [ChatRow] { rows.filter { $0.direction == .outgoing } }
    private func incoming(_ rows: [ChatRow]) -> [ChatRow] { rows.filter { $0.direction == .incoming } }

    /// The outgoing rows as the disk has them.
    private func onDisk() throws -> [ChatRow] {
        guard case .value(let rows) = phone.chat.rows(of: assistant) else { throw TestFailure.injected }
        return outgoing(rows)
    }

    /// Every text the user sent is with the computer: the assistant said
    /// it took it, or its counter has passed it (which of the two depends
    /// on whether a session was open when the assistant answered).
    private func computerHas(_ rows: [ChatRow]) -> Bool {
        let states = outgoing(rows).map(\.state)
        return !states.isEmpty && states.allSatisfy { $0 == .accepted || $0 == .settled }
    }

    private func offline() async {
        world.setOffline(true)
        world.dropConnections()
        await until("offline") { await self.phone.snapshot.relaysUp == 0 }
    }

    /// Waits until everything asked of the host through the front is done.
    private func done(_ front: ChatFront) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            front.onHost { _ in continuation.resume() }
        }
    }

    /// Waits until the phone has applied a wipe and erased its chat.
    /// `passingTime`: whether time passes meanwhile (the link's resends
    /// are due when it does).
    private func wiped(from before: ChatScope, passingTime: Bool = true) async {
        await until("the wipe was applied and the chat erased") {
            if passingTime { await self.phone.pass(seconds: 1) } else { await self.phone.host.tick() }
            let snapshot = await self.phone.snapshot
            return snapshot.scope != nil && snapshot.scope != before && !snapshot.mustErase
        }
    }

    // MARK: R1, the row says what became of a text before the link's file lets it go

    /// Codex's reproduction: both writes of a row's state fail, and the
    /// app ends at once (no repair has run). The answer whose row could
    /// not be written was not taken: the link still holds the text, the
    /// next start finds a row whose item the file holds, and the assistant
    /// answers the resend from its receipt. Nothing goes twice.
    func testAnswerWhoseRowCouldNotBeWrittenLeavesTheTextInTheLinkAndARestartSendsNothingTwice() async throws {
        try await pair()
        phone.chat.failNextStates(2)
        try await phone.host.say("once")
        await until("the assistant took the text") { self.world.texts == ["once"] }
        await until("the link's save was refused") { await self.phone.snapshot.custodyRefusals >= 1 }
        let held = await phone.snapshot.unanswered
        XCTAssertEqual(held, 1, "the link's file let the text go although its row does not say what became of it")
        XCTAssertEqual(try onDisk().map(\.state), [.draft], "the test did not leave the row a draft on the disk")
        var rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.queued], "a text whose answer could not be recorded is shown as received")

        await phone.restart()
        rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.queued])
        await phone.pass(seconds: 6)
        await phone.pass(seconds: 6)
        // The assistant says what it did with a text once. This phone
        // missed it, so all it knows is that the assistant's counter has
        // passed the text: "settled", not "the assistant took it".
        await until("answered") { await self.outgoing(self.phone.rows).map(\.state) == [.settled] }
        XCTAssertEqual(world.texts.count, 1, "the text was delivered twice")
        XCTAssertEqual(try onDisk().map(\.state), [.settled])
        await until("the link let the text go") { await self.phone.snapshot.unanswered == 0 }
        await phone.restart()
        await phone.pass(seconds: 6)
        XCTAssertEqual(world.texts.count, 1)
        rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.settled])
    }

    /// The crash boundary between the two commits of an answer: the row's
    /// outcome is on the disk and the link's save of the answer failed
    /// (as if the app had ended there). The row first, so: the text is
    /// still in the link's file, it is not sent as a new text, and the
    /// resend is answered from the assistant's receipt.
    func testRowSaysWhatBecameOfATextBeforeTheLinksFileLetsItGo() async throws {
        try await pair()
        world.act { _, assistant, _ in assistant.stop() }
        try await phone.host.say("ordered")
        let sent = await phone.rows
        let item = try XCTUnwrap(outgoing(sent).first?.itemID)
        // Every save of the link's file that would let the text go fails,
        // as if the app had ended at that point each time.
        phone.disk.failSaves { old, new in
            guard let old, let before = LinkFileProbe.read(old), let after = LinkFileProbe.read(new) else { return false }
            return before.items.contains { $0.itemID == item } && !after.items.contains { $0.itemID == item }
        }
        world.act { _, assistant, now in assistant.start(now: now) }
        await until("the assistant took the text") { self.world.texts == ["ordered"] }
        await until("the row says what became of it") { ((try? self.onDisk()).map { self.computerHas($0) }) == true }
        let before = try onDisk().map(\.state)
        let held = await phone.snapshot.unanswered
        XCTAssertEqual(held, 1, "the test did not make the link's save of the answer fail")

        phone.disk.failSaves(where: nil)
        await phone.restart()
        var rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), before)
        await phone.pass(seconds: 6)
        await phone.pass(seconds: 6)
        await until("the link let the text go") { await self.phone.snapshot.unanswered == 0 }
        XCTAssertEqual(world.texts.count, 1, "the text was delivered twice")
        rows = await phone.rows
        XCTAssertEqual(rows.count, 1)
    }

    // MARK: R2, no session while the chat cannot be read

    /// Codex's reproduction, for an acceptance and for a refusal: a text
    /// is in the link's file and its row is a draft on the disk; the app
    /// starts with a chat that cannot be read and a network that works.
    /// Nothing reaches the assistant until the rows were read and settled:
    /// there is no connection at all. Also across a second restart.
    func testNothingReachesTheAssistantWhileTheChatCannotBeRead() async throws {
        for refuse in [false, true] {
            world = TestWorld(clock: ManualClock())
            phone = TestPhone(world: world)
            try await pair()
            await offline()
            phone.chat.failNextStates(1)
            try await phone.host.say("held")
            XCTAssertEqual(try onDisk().map(\.state), [.draft], "the test did not leave the row a draft on the disk")
            if refuse { world.act { _, assistant, _ in assistant.refuseNext = 1 } }
            let dialled = world.everOpened

            for _ in 0..<2 {
                await phone.replaceHostWithoutStarting()
                phone.chat.setUnreadable(true)
                world.setOffline(false)
                await phone.host.start()
                for _ in 0..<3 { await phone.pass(seconds: 6) }
                let snapshot = await phone.snapshot
                XCTAssertFalse(snapshot.chatLoaded)
                XCTAssertEqual(snapshot.unanswered, 1)
                XCTAssertEqual(world.everOpened, dialled, "a relay was dialled while the chat could not be read (refusal: \(refuse))")
                await never("the assistant was reached while the chat could not be read (refusal: \(refuse))") {
                    !self.world.texts.isEmpty || !self.world.act { _, assistant, _ in assistant.refusedIDs }.isEmpty
                }
            }

            phone.chat.setUnreadable(false)
            await phone.pass(seconds: 3)
            await phone.pass(seconds: 6)
            await phone.pass(seconds: 6)
            if refuse {
                await until("refused") { await self.outgoing(self.phone.rows).map(\.state) == [.refused] }
                let rows = await phone.rows
                XCTAssertEqual(outgoing(rows).map(\.code), [PeerAssistant.refusalCode])
                XCTAssertTrue(world.texts.isEmpty, "a text the assistant refused was taken all the same")
            } else {
                await until("the assistant took the text") { self.world.texts == ["held"] }
                await until("answered") { await self.computerHas(self.phone.rows) }
            }
            await until("the link let the text go") { await self.phone.snapshot.unanswered == 0 }
            await phone.restart()
            await phone.pass(seconds: 6)
            await phone.pass(seconds: 6)
            XCTAssertEqual(world.texts.count, refuse ? 0 : 1, "delivered again (refusal: \(refuse))")
            XCTAssertEqual(world.act { _, assistant, _ in assistant.refusedIDs }.count, refuse ? 1 : 0)
            let rows = await phone.rows
            if refuse { XCTAssertEqual(outgoing(rows).map(\.state), [.refused]) } else { XCTAssertTrue(computerHas(rows)) }
            await phone.host.stop()
        }
    }

    /// "Try again" is refused while the chat cannot be read: nothing is
    /// handed to the link then.
    func testTryAgainIsRefusedWhileTheChatCannotBeRead() async throws {
        try await pair()
        phone.disk.failNextSaves(1)
        let id = try await phone.host.say("second try")
        var rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.code), [ChatRow.unsent])
        // The chat stops being readable (a write of another text reports
        // a failure and cannot be read back).
        phone.chat.failNextAdds(1, afterWriting: true)
        phone.chat.setUnreadable(true)
        _ = try? await phone.host.say("another")
        let loaded = await phone.snapshot.chatLoaded
        XCTAssertFalse(loaded, "the test did not make the chat unreadable")
        do {
            try await phone.host.retry(localID: id)
            XCTFail("a text was handed to the link while the chat could not be read")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .notReady)
        }
        await phone.pass(seconds: 6)
        await never("it reached the assistant") { !self.world.texts.isEmpty }

        phone.chat.setUnreadable(false)
        await phone.pass(seconds: 2)
        await pairedAndReconciled()
        try await phone.host.retry(localID: id)
        await until("the assistant took the text") { self.world.texts == ["second try"] }
        await phone.pass(seconds: 6)
        XCTAssertEqual(world.texts.count, 1)
        rows = await phone.rows
        // The other text was written and the user was told it was not
        // sent: it says so, and was not sent by itself.
        XCTAssertEqual(outgoing(rows).map(\.text), ["second try", "another"])
        XCTAssertEqual(outgoing(rows).last?.code, ChatRow.unsent)
    }

    // MARK: R3, what the interface holds belongs to one chat

    /// A text held as "not sent", and the app's own notice, do not outlive
    /// a wipe on the computer: they are not shown, not kept, and a tap on
    /// what the user still saw sends nothing.
    func testWhatTheInterfaceHoldsDoesNotOutliveAWipe() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        hop.run()
        let before = try XCTUnwrap(front.scope)
        phone.chat.failNextAdds(1)
        let id = try XCTUnwrap(front.send("typed before the wipe"))
        await done(front)
        hop.run()
        front.note("the app's own word")
        XCTAssertEqual(front.extras.map(\.text), ["typed before the wipe", "the app's own word"])

        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        await wiped(from: before)
        hop.run()
        XCTAssertNotEqual(front.scope, before)
        XCTAssertTrue(front.extras.isEmpty, "a text typed before the wipe is still shown after it")
        XCTAssertEqual(front.heldCount, 0, "a text typed before the wipe is still kept after it")
        front.retry(id)
        await done(front)
        await phone.pass(seconds: 6)
        await never("a text typed before the wipe was sent after it") { !self.world.texts.isEmpty }
        let rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)
    }

    /// The wipe comes between the host's refusal of a text and the moment
    /// the interface hears of it. Whichever of the two reaches the
    /// interface first, the text is not there afterwards.
    func testWipeBetweenARefusalAndTheInterfaceHearingOfIt() async throws {
        for refusalFirst in [true, false] {
            world = TestWorld(clock: ManualClock())
            phone = TestPhone(world: world)
            let hop = ManualHop()
            let front = phone.front(hop)
            try await pair()
            // (Third slice) the phone reads the computer's state by itself
            // once a session is open; its report must not be among what is
            // held back below (it would be applied out of its order).
            await until("the computer's state was read") { await self.phone.snapshot.remote.state != nil }
            await done(front)
            hop.run()
            let before = try XCTUnwrap(front.scope)
            phone.chat.failNextAdds(1)
            front.send("typed before the wipe")
            await done(front)
            // The host has refused it. What tells the interface so waits,
            // and nothing else.
            XCTAssertEqual(hop.count, 1, "the test does not have exactly the refusal on its way")
            let refusal = (0..<hop.count).map { _ in hop.take(0) }
            XCTAssertTrue(front.extras.isEmpty)

            try world.act { _, assistant, now in try assistant.wipe(now: now) }
            await wiped(from: before)
            if refusalFirst {
                refusal.forEach { $0() }
                hop.run()
            } else {
                hop.run()
                refusal.forEach { $0() }
            }
            XCTAssertNotEqual(front.scope, before)
            XCTAssertTrue(front.extras.isEmpty, "a text typed before the wipe is shown after it (refusal first: \(refusalFirst))")
            XCTAssertEqual(front.heldCount, 0, "a text typed before the wipe is kept after it (refusal first: \(refusalFirst))")
            await phone.host.stop()
        }
    }

    /// Work that names a chat is refused when that is not the chat of the
    /// moment it arrives: after a wipe, and in a later pairing with the
    /// same assistant. Nothing is written or composed for it.
    func testWorkForAnEarlierChatIsRefused() async throws {
        try await pair()
        let first = try await scope()
        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        await wiped(from: first)
        await pairedAndReconciled()
        let second = try await scope()
        XCTAssertEqual(second.assistant, first.assistant)
        XCTAssertEqual(second.device, first.device)
        XCTAssertNotEqual(second.wipe, first.wipe)
        do {
            try await phone.host.say("typed before the wipe", scope: first)
            XCTFail("a text typed before the wipe was taken after it")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .notReady)
        }
        let untouched = await phone.host.forget(scope: first)
        XCTAssertEqual(untouched, .unchanged, "\"forget\" meant for the chat before the wipe ended the pairing")
        var rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)
        XCTAssertTrue(try onDisk().isEmpty)

        // A later pairing with the same assistant is another chat.
        _ = await phone.host.forget(scope: second)
        await until("the assistant was told") { self.world.act { _, assistant, _ in assistant.unpaired.count } == 1 }
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        let third = try await scope()
        XCTAssertEqual(third.assistant, second.assistant)
        XCTAssertNotEqual(third.device, second.device, "a new pairing has the device key of the one before")
        for old in [first, second] {
            do {
                try await phone.host.say("typed in an earlier pairing", scope: old)
                XCTFail("a text typed in an earlier pairing was taken in a later one")
            } catch let refusal as PhoneHost.Refusal {
                XCTAssertEqual(refusal, .notReady)
            }
        }
        await phone.pass(seconds: 6)
        await never("it reached the assistant") { !self.world.texts.isEmpty }
        rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)
        try await phone.host.say("typed here", scope: third)
        await until("the assistant took the text") { self.world.texts == ["typed here"] }
        rows = await phone.rows
        XCTAssertEqual(rows.map(\.scope), [third], "a row does not carry the chat it was written in")
    }

    /// The same for what the interface holds: a text held as "not sent" in
    /// one pairing is not shown or kept in a later pairing with the same
    /// assistant.
    func testWhatTheInterfaceHoldsDoesNotOutliveItsPairing() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        hop.run()
        phone.chat.failNextAdds(1)
        front.send("typed in the first pairing")
        await done(front)
        hop.run()
        XCTAssertEqual(front.extras.count, 1)

        _ = await phone.host.forget()
        await until("the assistant was told") { self.world.act { _, assistant, _ in assistant.unpaired.count } == 1 }
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        hop.run()
        XCTAssertEqual(front.snapshot.assistant, assistant)
        XCTAssertTrue(front.extras.isEmpty, "a text of the pairing before is shown in the new one")
        XCTAssertEqual(front.heldCount, 0, "a text of the pairing before is kept in the new one")
    }

    /// A text typed while the host does not know which chat there is (its
    /// storage cannot be read) is not dropped and not sent: it is held as
    /// not sent for the chat there was, shown when that is the chat again,
    /// and a tap sends it once.
    func testTextTypedWhileTheStorageCannotBeReadIsHeldForItsChat() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        hop.run()
        phone.disk.failNextSaves(1, thenUnreadable: true)
        front.send("first")
        await done(front)
        hop.run()
        XCTAssertTrue(front.snapshot.indeterminate, "the test did not make the storage unreadable")
        XCTAssertNil(front.scope)
        let id = try XCTUnwrap(front.send("typed blind"), "a text typed while the storage could not be read was dropped")
        await done(front)
        hop.run()
        XCTAssertTrue(front.extras.isEmpty)
        XCTAssertEqual(front.heldCount, 1)

        phone.disk.setUnreadable(false)
        await phone.pass(seconds: 6)
        await pairedAndReconciled()
        hop.run()
        XCTAssertEqual(front.extras.map(\.text), ["typed blind"])
        await phone.pass(seconds: 6)
        await never("a text was sent by itself") { !self.world.texts.isEmpty }
        front.retry(id)
        await done(front)
        await until("the assistant took the text") { self.world.texts == ["typed blind"] }
        hop.run()
        XCTAssertTrue(front.extras.isEmpty, "the text is shown twice")
        XCTAssertEqual(front.rows.map(\.text), ["first", "typed blind"])
        XCTAssertEqual(front.rows.first.map { front.mark(of: $0) }, .unsent)
    }

    /// Rows the store holds for the same assistant from another pairing
    /// are not this chat's: not shown in it, not settled against this
    /// pairing's file, and an entry of this pairing that has the number
    /// one of them has is stored all the same (it would otherwise be
    /// acknowledged and missing).
    func testRowsOfAnotherChatWithTheSameAssistantAreNotThisChats() async throws {
        try await pair()
        var other = try await scope()
        other.device = String(repeating: "c", count: 64)
        let time = world.clock.now().milliseconds
        try phone.chat.add(ChatRow(
            localID: UUID().uuidString, scope: other, direction: .outgoing, number: nil, itemID: "a1a2a3a4a5a6a7a8", role: "user", kind: .text,
            text: "typed in another pairing", sentAt: time, state: .queued, code: nil))
        try phone.chat.add(ChatRow(
            localID: UUID().uuidString, scope: other, direction: .incoming, number: 1, itemID: "b1b2b3b4b5b6b7b8", role: "assistant", kind: .text,
            text: "answered in another pairing", sentAt: time, state: .shown, code: nil))
        await phone.restart()
        await phone.pass(seconds: 6)
        await pairedAndReconciled()
        var rows = await phone.rows
        XCTAssertTrue(rows.isEmpty, "rows of another pairing are shown in this chat")
        guard case .value(let kept) = phone.chat.rows(of: assistant) else { return XCTFail("the chat cannot be read") }
        XCTAssertEqual(kept.map(\.state), [.queued, .shown], "a row of another pairing was settled against this pairing's file")

        try world.act { _, assistant, now in try assistant.post("answered here", now: now) }
        await until("shown") { await self.incoming(self.phone.rows).map(\.text) == ["answered here"] }
        await until("acknowledged") { self.world.device?.acknowledged == 1 }
        await phone.restart()
        rows = await phone.rows
        XCTAssertEqual(rows.map(\.text), ["answered here"], "an entry was acknowledged and is not in the chat")
        XCTAssertEqual(rows.map(\.number), [1])
        await never("a text of another pairing was sent") { !self.world.texts.isEmpty }
    }

    /// A text typed before a wipe that still waits at the relays (no relay
    /// has said it holds it) is withdrawn when the chat is erased: it is
    /// not published after the phone confirmed the erase.
    func testTextStillWaitingAtTheRelaysIsWithdrawnByAWipe() async throws {
        try await pair()
        let before = try await scope()
        await until("the pairing's publishes are done") { await self.phone.snapshot.waitingPublishes == 0 }
        world.act { room, _, _ in room.relay.faults.ignoreNext = 1 }
        try await phone.host.say("typed before the wipe")
        await until("the relay threw the text's wrap away") { self.world.act { room, _, _ in room.relay.faults.ignoreNext } == 0 }
        let waiting = await phone.snapshot.waitingPublishes
        XCTAssertGreaterThanOrEqual(waiting, 1, "the test's publish does not wait for an answer")
        let already = await phone.snapshot.withdrawn
        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        // No time passes: the link's own resend is not due.
        await wiped(from: before, passingTime: false)
        let after = await phone.snapshot.withdrawn
        XCTAssertGreaterThan(after, already, "what waited at the relays for the erased chat was not withdrawn")
        for _ in 0..<4 { await phone.pass(seconds: 6) }
        await never("a text typed before the wipe reached the assistant after it") { !self.world.texts.isEmpty }
    }

    // MARK: R4, a text is stored whole

    /// A text with U+0000 and with characters outside ASCII, sent and
    /// answered, is on the disk byte for byte after a restart: the user's
    /// own text and the assistant's answer.
    func testTextWithNULAndNonASCIICharactersSurvivesBothWaysAndARestart() async throws {
        try await pair()
        world.act { _, assistant, _ in assistant.echo = true }
        let text = "prima\u{0}dopo è 日本語 🐴 fine"
        try await phone.host.say(text)
        await until("the assistant took the text") { self.world.texts.count == 1 }
        XCTAssertEqual(world.texts.map { Array($0.utf8) }, [Array(text.utf8)], "the assistant did not get the text whole")
        await until("answered") { await self.incoming(self.phone.rows).count == 1 }
        await until("acknowledged") { self.world.device?.acknowledged == 1 }

        await phone.restart()
        let rows = await phone.rows
        XCTAssertEqual(rows.map { Array($0.text.utf8) }, [Array(text.utf8), Array(("Echo: " + text).utf8)], "a text is not on the disk as it was sent")
    }

    // MARK: R5, a mark says what is known and no more

    /// An open connection is not evidence that a text was sent: while the
    /// relay answers nothing, the text is "sending". It is "sent" when the
    /// relay said OK to its wrap, and "received" when the assistant
    /// settled it.
    func testMarksUnderATextSayWhatIsKnown() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        hop.run()
        await until("the pairing's publishes are done") { await self.phone.snapshot.waitingPublishes == 0 }
        world.act { room, assistant, _ in
            assistant.stop()
            room.relay.faults.ignoreNext = 1_000
        }
        front.send("how far")
        await done(front)
        await until("the relay threw the text's wrap away") { self.world.act { room, _, _ in room.relay.faults.ignoreNext } < 1_000 }
        hop.run()
        XCTAssertEqual(front.snapshot.relaysUp, 1, "the test has no open connection")
        let row = try XCTUnwrap(front.rows.first)
        XCTAssertEqual(front.mark(of: row), .sending, "a text no relay has answered for is shown as sent")

        world.act { room, _, _ in room.relay.faults.ignoreNext = 0 }
        await phone.pass(seconds: 11)
        await phone.pass(seconds: 6)
        await until("a relay said OK") {
            hop.run()
            return front.rows.first.map { front.mark(of: $0) } == .sent
        }
        world.act { _, assistant, now in assistant.start(now: now) }
        await phone.pass(seconds: 6)
        await until("the assistant has it") {
            hop.run()
            return front.rows.first.map { front.mark(of: $0) } == .received
        }
        // What the assistant's counter vouches for is received too (the
        // computer has it), and never "refused" or "not known".
        var counted = try XCTUnwrap(front.rows.first)
        counted.state = .settled
        XCTAssertEqual(front.mark(of: counted), .received)
        // Offline, a text waits.
        await offline()
        front.send("typed offline")
        await done(front)
        hop.run()
        XCTAssertEqual(front.rows.last.map { front.mark(of: $0) }, .waiting)
    }

    /// A text typed offline is not handed to a relay before a session is
    /// open, although the link's own resend of it is due earlier: the
    /// assistant would answer it at once, and the link does not use an
    /// answer that comes while no session is open (here it would be a
    /// refusal, which the assistant says once).
    func testTextIsNotHandedToTheRelaysBeforeASessionIsOpen() async throws {
        try await pair()
        await until("the pairing's publishes are done") { await self.phone.snapshot.waitingPublishes == 0 }
        await offline()
        // The computer is off: the phone's hello gets no answer, so no
        // session opens until the computer is back.
        world.act { _, assistant, _ in
            assistant.refuseNext = 1
            assistant.stop()
        }
        let assistantKey = assistant
        func atTheRelayForTheAssistant() -> Int {
            world.act { room, _, _ in room.relay.storedEvents.filter { $0.tagValues("p").contains(assistantKey) }.count }
        }
        try await phone.host.say("typed offline")
        world.setOffline(false)
        await phone.pass(seconds: 3)
        await until("the phone's hello is at the relay") {
            let snapshot = await self.phone.snapshot
            return snapshot.relaysUp == 1 && snapshot.opening && snapshot.waitingPublishes == 0
        }
        let before = atTheRelayForTheAssistant()
        // Three seconds on, the text's resend is due (5 s after it was
        // typed); the hello's is not (5 s after the reconnection).
        await phone.pass(seconds: 3)
        await never("a text was handed to a relay before a session was open") { atTheRelayForTheAssistant() != before }
        var snapshot = await phone.snapshot
        XCTAssertFalse(snapshot.reconciled, "the test's session opened")

        // The computer is back: the session opens, the text goes out, the
        // assistant answers, and the answer is used.
        world.act { _, assistant, now in assistant.start(now: now) }
        await until("the text was answered") {
            await self.phone.pass(seconds: 1)
            return await self.outgoing(self.phone.rows).map(\.state) != [.queued]
        }
        let rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.refused])
        XCTAssertEqual(outgoing(rows).map(\.code), [PeerAssistant.refusalCode])
        snapshot = await phone.snapshot
        XCTAssertTrue(snapshot.reconciled)
        XCTAssertTrue(world.texts.isEmpty)
    }

    /// A text that was handed to the relays while a session was open, and
    /// that no relay has accepted when every connection goes, does not
    /// wait there for the next connection: it would be published before
    /// the next session is open. It goes out when that session opens, once.
    func testTextWaitingForARelayIsWithdrawnWhenTheSessionEnds() async throws {
        try await pair()
        await until("the pairing's publishes are done") { await self.phone.snapshot.waitingPublishes == 0 }
        world.act { room, _, _ in room.relay.faults.ignoreNext = 1 }
        try await phone.host.say("no relay has it yet")
        await until("the relay threw the text's wrap away") { self.world.act { room, _, _ in room.relay.faults.ignoreNext } == 0 }
        var waiting = await phone.snapshot.waitingPublishes
        XCTAssertEqual(waiting, 1, "the test's publish does not wait for an answer")
        await offline()
        waiting = await phone.snapshot.waitingPublishes
        XCTAssertEqual(waiting, 0, "a text waits at the relays although no session is open")
        world.setOffline(false)
        await phone.pass(seconds: 3)
        await phone.pass(seconds: 6)
        await until("the assistant took the text") { self.world.texts == ["no relay has it yet"] }
        await until("answered") { await self.computerHas(self.phone.rows) }
        await phone.pass(seconds: 6)
        XCTAssertEqual(world.texts.count, 1)
    }

    /// A text the assistant refused says so, stays so across a restart, is
    /// not sent again and cannot be sent again with a tap.
    func testTextTheAssistantRefusedSaysSoAlsoAfterARestart() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        world.act { _, assistant, _ in assistant.refuseNext = 1 }
        let id = try await phone.host.say("no thanks")
        await until("the row says refused") { await self.outgoing(self.phone.rows).map(\.state) == [.refused] }
        XCTAssertEqual(try onDisk().map(\.code), [PeerAssistant.refusalCode])
        hop.run()
        XCTAssertEqual(front.rows.first.map { front.mark(of: $0) }, .refused)
        await phone.restart()
        await phone.pass(seconds: 6)
        let rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.refused])
        XCTAssertEqual(outgoing(rows).map(\.code), [PeerAssistant.refusalCode])
        do {
            try await phone.host.retry(localID: id)
            XCTFail("a text the assistant refused was sent again")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .notReady)
        }
        await phone.pass(seconds: 6)
        XCTAssertTrue(world.texts.isEmpty)
        XCTAssertEqual(world.act { _, assistant, _ in assistant.refusedIDs }.count, 1)
    }

    /// The refusal could not be written to the row when it came (so the
    /// link kept the text), and the assistant says what it did only once.
    /// In the same run the refusal is remembered, and the row says
    /// "refused" when the text leaves the link. After a restart all that
    /// can be known is that the assistant's counter has passed the text:
    /// the row says "settled" (the computer has it), **never "accepted"**
    /// (the assistant said it took it): nothing is read into "not in the
    /// link's file" that the assistant did not say.
    func testRefusalThatCouldNotBeRecordedIsRefusedInTheSameRunAndOnlySettledAfterARestart() async throws {
        for restart in [false, true] {
            world = TestWorld(clock: ManualClock())
            phone = TestPhone(world: world)
            try await pair()
            world.act { _, assistant, _ in assistant.refuseNext = 1 }
            phone.chat.failNextStates(2)
            let id = try await phone.host.say("no thanks")
            await until("the assistant refused it") { self.world.act { _, assistant, _ in assistant.refusedIDs }.count == 1 }
            await until("the link's save was refused") { await self.phone.snapshot.custodyRefusals >= 1 }
            var rows = await phone.rows
            XCTAssertEqual(outgoing(rows).map(\.state), [.queued])
            let held = await phone.snapshot.unanswered
            XCTAssertEqual(held, 1)
            if restart { await phone.restart() }
            var taken = false
            await until("the text left the link (restart: \(restart))") {
                await self.phone.pass(seconds: 6)
                if await self.outgoing(self.phone.rows).first?.state == .accepted { taken = true }
                return await self.phone.snapshot.unanswered == 0
            }
            XCTAssertFalse(taken, "a text the assistant refused is recorded as taken by it (restart: \(restart))")
            rows = await phone.rows
            XCTAssertEqual(outgoing(rows).map(\.state), [restart ? .settled : .refused], "restart: \(restart)")
            XCTAssertEqual(try onDisk().map(\.state), [restart ? .settled : .refused])
            do {
                try await phone.host.retry(localID: id)
                XCTFail("a text the assistant has was sent again")
            } catch let refusal as PhoneHost.Refusal {
                XCTAssertEqual(refusal, .notReady)
            }
            await phone.pass(seconds: 6)
            XCTAssertTrue(world.texts.isEmpty)
            XCTAssertEqual(world.act { _, assistant, _ in assistant.refusedIDs }.count, 1)
            await phone.host.stop()
        }
    }

    /// A text long enough to travel in several parts is received when the
    /// assistant has every part, and not before; and it arrives whole, once.
    func testTextInSeveralPartsIsReceivedWhenEveryPartIs() async throws {
        try await pair()
        let text = String(repeating: "Una frase abbastanza lunga da riempire più di un involucro. ", count: 3_000)
        try await phone.host.say(text)
        let waiting = await phone.snapshot.unanswered
        XCTAssertGreaterThan(waiting, 1, "the test's text travels in one part")
        var early = false
        await until("the assistant took the text", timeout: 30) {
            let rows = await self.phone.rows
            let snapshot = await self.phone.snapshot
            if self.computerHas(rows), snapshot.unanswered > 0 { early = true }
            await self.phone.host.tick()
            return self.world.texts.count == 1 && snapshot.unanswered == 0
        }
        XCTAssertFalse(early, "a text in parts was shown as received before every part was")
        XCTAssertEqual(world.texts.first?.utf8.count, text.utf8.count)
        await until("received") { await self.computerHas(self.phone.rows) }
        await phone.pass(seconds: 6)
        XCTAssertEqual(world.texts.count, 1)
    }

    // MARK: R6, what an interrupted write left beside the link's file

    private func names(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    /// Plants what a write of the link's file leaves when the app ends
    /// between writing its temporary copy and renaming it: a complete copy
    /// of the document, under the name such a copy has.
    private func leaveCopy(in directory: URL) throws -> URL {
        let file = directory.appendingPathComponent(LinkFile.app.rawValue)
        let copy = directory.appendingPathComponent(DurableFile.temporaryPrefix(of: file) + UUID().uuidString + DurableFile.temporarySuffix)
        try Data(contentsOf: file).write(to: copy)
        return copy
    }

    /// With real files: a copy of the link's file that an interrupted
    /// write left behind (it holds a queued text) is removed at the next
    /// start, when a pairing ends, and with a chat the user deletes.
    func testCopyLeftByAnInterruptedWriteIsRemovedAtAStartAndWithTheChat() async throws {
        phone = TestPhone(world: world, realFiles: true)
        try await pair()
        await offline()
        try await phone.host.say("a queued secret")
        var copy = try leaveCopy(in: phone.directory)
        XCTAssertNotNil(try Data(contentsOf: copy).range(of: Data("a queued secret".utf8)), "the test's copy does not hold the text")

        await phone.restart()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "the copy survived a start")
        let rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.queued])

        copy = try leaveCopy(in: phone.directory)
        let assistant = world.act { _, assistant, _ in assistant.publicKey.hex }
        _ = await phone.host.forget()
        let snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
        XCTAssertFalse(snapshot.mustErase)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "the copy survived \"forget\"")
        // "Forget" keeps the chat (the text is in the chat's database and
        // nowhere else); deleting the chat leaves nothing of it. A copy
        // of the link's file that is found then goes with it.
        copy = try leaveCopy(in: phone.directory)
        try await phone.host.deleteChat(assistant: assistant)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "the copy survived the chat's deletion")
        // Nothing in the directory holds the text any more.
        for name in names(in: phone.directory) {
            let data = (try? Data(contentsOf: phone.directory.appendingPathComponent(name))) ?? Data()
            XCTAssertNil(data.range(of: Data("a queued secret".utf8)), "\(name) still holds the text")
        }
    }

    /// The same duty after a wipe, and it is a duty: while the copy cannot
    /// be removed the erase is not confirmed to the link; it is done later
    /// by the host itself, and then the copy is gone.
    func testEraseIsNotConfirmedWhileACopyOfTheLinksFileIsLeft() async throws {
        try await pair()
        let before = try await scope()
        world.act { _, assistant, _ in assistant.echo = true }
        try await phone.host.say("before the wipe")
        await until("answered") { await self.incoming(self.phone.rows).count == 1 }
        phone.disk.leaveCopy()
        phone.disk.failNextSweeps(1)
        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        var confirmedWithACopyLeft = false
        await until("the wipe was applied and the erase confirmed") {
            await self.phone.pass(seconds: 2)
            let snapshot = await self.phone.snapshot
            let applied = snapshot.scope != nil && snapshot.scope != before
            if applied, !snapshot.mustErase, !self.phone.disk.copies.isEmpty { confirmedWithACopyLeft = true }
            return applied && !snapshot.mustErase
        }
        XCTAssertFalse(confirmedWithACopyLeft, "the erase was confirmed with a copy of the link's file left")
        XCTAssertTrue(phone.disk.copies.isEmpty, "a copy of the link's file outlived the erase")
    }

    // MARK: R7, the relays are read as fast as the host takes

    /// A relay sends far more than the host takes (the host is kept busy):
    /// reading stops at the bound instead of filling memory, goes on when
    /// the host has taken what waited, and nothing is lost on the way.
    func testRelayThatFloodsIsReadOnlyAsFastAsTheHostTakes() async throws {
        try await pair()
        let base = world.framesHandedOver
        world.clock.hold()
        world.flood(500)
        await until("the socket stopped reading") { self.world.framesHeldBack > 0 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let read = world.framesHandedOver - base
        XCTAssertLessThanOrEqual(read, ReadingGate.highWater + 1, "the relay was read far ahead of the host")
        XCTAssertGreaterThanOrEqual(world.framesHeldBack, 500 - ReadingGate.highWater - 1)

        world.clock.release()
        // (The relay's answers to the phone's own publishes are frames too.)
        await until("everything was read once the host took it") {
            self.world.framesHandedOver - base >= 500 && self.world.framesHeldBack == 0
        }
        XCTAssertEqual(world.framesHeldBack, 0, "read: \(world.framesHandedOver - base), connections: \(world.connections)")
        let snapshot = await phone.snapshot
        XCTAssertGreaterThanOrEqual(snapshot.readingPauses, 1)
        XCTAssertLessThanOrEqual(snapshot.mostFramesWaiting, ReadingGate.highWater + 1)
        XCTAssertEqual(snapshot.relaysUp, 1)
        // And the link still works.
        try await phone.host.say("after the flood")
        await until("the assistant took the text") { self.world.texts == ["after the flood"] }
    }

    /// That a connection ended is passed on while reading is stopped: the
    /// host's session rule depends on it.
    func testEndOfAConnectionIsPassedOnWhileReadingIsStopped() async throws {
        try await pair()
        world.clock.hold()
        world.flood(300)
        await until("the socket stopped reading") { self.world.framesHeldBack > 0 }
        world.setOffline(true)
        world.dropConnections()
        world.clock.release()
        await until("the host knows every connection is gone") { await self.phone.snapshot.relaysUp == 0 }
        let snapshot = await phone.snapshot
        XCTAssertFalse(snapshot.reconciled, "a session survived the loss of every connection")
        world.setOffline(false)
        await phone.pass(seconds: 3)
        await phone.pass(seconds: 6)
        await pairedAndReconciled()
        try await phone.host.say("after the flood")
        await until("the assistant took the text") { self.world.texts == ["after the flood"] }
    }
}

/// The order between the chat and the link's file (`LinkCustody`), on its
/// own: documents in, what the chat holds afterwards out.
final class CustodyTests: XCTestCase {
    private var directory: URL!
    private var store: FaultyChatStore!
    private var book: ChatBook!
    private var custody: LinkCustody!
    private let scope = ChatScope(assistant: String(repeating: "a", count: 64), device: String(repeating: "d", count: 64), wipe: 3)

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-custody-\(UUID().uuidString)", isDirectory: true)
        try? DurableFile.prepareDirectory(directory)
        store = FaultyChatStore(inner: SQLiteChatStore(url: directory.appendingPathComponent("chat.sqlite")))
        book = ChatBook(store: store)
        custody = LinkCustody(book: book, clock: ManualClock())
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// The link's file, as far as the custody reads it.
    private func file(
        _ items: [(Int64, String)], have: Int64 = 0, wipe: Int64 = 3, assistant: String? = nil, paired: Bool = true, duties: [String] = []
    ) -> [UInt8] {
        let list = items.map { #"{"gen":\#(wipe),"seq":\#($0.0),"mid":"\#($0.1)"}"# }.joined(separator: ",")
        let owed = duties.map { "\"\($0)\"" }.joined(separator: ",")
        return Array(#"{"v":1,"assistant":"\#(assistant ?? scope.assistant)","name":"Bree","paired":\#(paired),"gen":\#(wipe),"have":\#(have),"erase":[\#(owed)],"items":[\#(list)]}"#.utf8)
    }

    private func open(_ items: [String]) throws {
        book.turn(to: scope)
        XCTAssertTrue(book.read())
        for item in items {
            try book.append(ChatRow(
                localID: UUID().uuidString, scope: scope, direction: .outgoing, number: nil, itemID: item, role: "user", kind: .text,
                text: "text of \(item)", sentAt: 0, state: .queued, code: nil))
        }
    }

    private func stored() -> [ChatRow] {
        guard case .value(let rows) = store.rows(of: scope.assistant) else { return [] }
        return rows
    }

    func testRowIsWrittenBeforeItsItemLeavesAndTheSaveIsRefusedOtherwise() throws {
        try open(["aa"])
        // The chat is not loaded: the save is refused, nothing is written.
        book.distrust()
        XCTAssertThrowsError(try custody.prepare(current: .bytes(file([(1, "aa")])), next: file([]))) {
            XCTAssertEqual($0 as? LinkCustody.Refusal, .chatNotLoaded)
        }
        XCTAssertEqual(stored().map(\.state), [.queued])
        XCTAssertTrue(book.read())
        // The row cannot be written: refused.
        store.failNextStates(1)
        XCTAssertThrowsError(try custody.prepare(current: .bytes(file([(1, "aa")])), next: file([]))) {
            XCTAssertEqual($0 as? LinkCustody.Refusal, .chatNotWritten)
        }
        XCTAssertEqual(stored().map(\.state), [.queued])
        XCTAssertEqual(book.rows.map(\.state), [.queued], "a state that was not written is shown")
        XCTAssertEqual(custody.refusals, 2)
        // It can: the row says the assistant's counter has passed it,
        // which is all this save says.
        try custody.prepare(current: .bytes(file([(1, "aa")])), next: file([]))
        XCTAssertEqual(stored().map(\.state), [.settled])
        XCTAssertEqual(book.rows.map(\.state), [.settled])
    }

    /// The assistant says what it did with a text once. When the save
    /// that would have recorded it was refused, the answer is remembered
    /// for this run: the counter alone lets the item go later, and the row
    /// says what the assistant said.
    func testAnswerThatCouldNotBeRecordedIsNotForgottenInTheSameRun() throws {
        try open(["aa", "bb"])
        let all: [(Int64, String)] = [(1, "aa"), (2, "bb")]
        custody.call = .answer(itemID: "aa", number: 1, state: .refused, code: "parts")
        store.failNextStates(1)
        XCTAssertThrowsError(try custody.prepare(current: .bytes(file(all)), next: file([(2, "bb")])))
        custody.call = .answer(itemID: "bb", number: 2, state: .accepted, code: nil)
        store.failNextStates(1)
        XCTAssertThrowsError(try custody.prepare(current: .bytes(file(all)), next: file([(1, "aa")])))
        // Later, the counter alone (a hello): both leave.
        custody.call = .hello(lostThrough: nil)
        try custody.prepare(current: .bytes(file(all)), next: file([]))
        XCTAssertEqual(stored().map(\.state), [.refused, .accepted])
        XCTAssertEqual(stored().map(\.code), ["parts", nil])
    }

    /// Which words of the assistant say what became of a text: only those
    /// that settle it. A word that settles nothing ("stale", which makes
    /// the link open a session, and so save its file) says nothing.
    func testOnlyAnAnswerThatSettlesSaysWhatBecameOfAText() {
        func said(_ word: String, _ code: String? = nil) -> LinkCall { LinkCall.answer(itemID: "aa", number: 3, word: word, code: code) }
        for word in ["message", "queued", "held", "buffered", "signin", "result"] {
            XCTAssertEqual(said(word), .answer(itemID: "aa", number: 3, state: .accepted, code: nil), word)
        }
        XCTAssertEqual(said("refused", "parts"), .answer(itemID: "aa", number: 3, state: .refused, code: "parts"))
        XCTAssertEqual(said("refused"), .answer(itemID: "aa", number: 3, state: .refused, code: "refused"))
        XCTAssertEqual(said("uncertain"), .answer(itemID: "aa", number: 3, state: .unknown, code: ChatRow.uncertain))
        XCTAssertEqual(said("accepted"), .answer(itemID: "aa", number: 3, state: .settled, code: nil))
        for word in ["in_progress", "not_saved", "unresolved", "stale", "conflict", "expired", "a word of a later version", ""] {
            XCTAssertEqual(said(word), .other, "\"\(word)\" settles nothing and was taken for an answer")
        }
    }

    func testAnswerSaysWhatBecameOfATextAndARefusalStands() throws {
        try open(["aa", "bb", "cc", "dd"])
        let all: [(Int64, String)] = [(1, "aa"), (2, "bb"), (3, "cc"), (4, "dd")]
        custody.call = .answer(itemID: "aa", number: 1, state: .accepted, code: nil)
        try custody.prepare(current: .bytes(file(all)), next: file(Array(all.dropFirst())))
        custody.call = .answer(itemID: "bb", number: 2, state: .refused, code: "parts")
        try custody.prepare(current: .bytes(file(Array(all.dropFirst()))), next: file(Array(all.dropFirst(2))))
        custody.call = .answer(itemID: "cc", number: 3, state: .unknown, code: ChatRow.uncertain)
        try custody.prepare(current: .bytes(file(Array(all.dropFirst(2)))), next: file(Array(all.dropFirst(3))))
        // An answer about another item than the one that leaves says
        // nothing about it: only the counter does.
        custody.call = .answer(itemID: "zz", number: 9, state: .refused, code: "other")
        try custody.prepare(current: .bytes(file(Array(all.dropFirst(3)))), next: file([]))
        XCTAssertEqual(stored().map(\.state), [.accepted, .refused, .unknown, .settled])
        XCTAssertEqual(stored().map(\.code), [nil, "parts", ChatRow.uncertain, nil])
    }

    func testTextInPartsIsReceivedWithItsLastPartAndRefusedWithAnyPart() throws {
        try open(["aa", "bb"])
        let all: [(Int64, String)] = [(1, "aa"), (2, "aa"), (3, "aa"), (4, "bb"), (5, "bb")]
        // The first two parts leave: not received yet.
        try custody.prepare(current: .bytes(file(all)), next: file(Array(all.dropFirst(2))))
        XCTAssertEqual(stored().map(\.state), [.queued, .queued], "a text in parts was received before its last part")
        // The last part of the first text and a part of the second, of
        // which the assistant refuses that part.
        custody.call = .answer(itemID: "bb", number: 4, state: .refused, code: "parts")
        try custody.prepare(current: .bytes(file(Array(all.dropFirst(2)))), next: file([(3, "aa"), (5, "bb")]))
        XCTAssertEqual(stored().map(\.state), [.queued, .refused])
        custody.call = .other
        try custody.prepare(current: .bytes(file([(3, "aa"), (5, "bb")])), next: file([]))
        XCTAssertEqual(stored().map(\.state), [.settled, .refused], "a refused text became received with its last part")
    }

    func testLostNoticeIsStoredBeforeThePositionMoves() throws {
        try open([])
        // Not a hello that calls numbers lost: the position moves, no notice.
        try custody.prepare(current: .bytes(file([], have: 2)), next: file([], have: 5))
        XCTAssertTrue(stored().isEmpty)
        custody.call = .hello(lostThrough: 9)
        // The chat cannot be written: the position does not move.
        store.failNextAdds(1)
        XCTAssertThrowsError(try custody.prepare(current: .bytes(file([], have: 5)), next: file([], have: 9)))
        XCTAssertTrue(stored().isEmpty)
        try custody.prepare(current: .bytes(file([], have: 5)), next: file([], have: 9))
        try custody.prepare(current: .bytes(file([], have: 5)), next: file([], have: 9))
        XCTAssertEqual(stored().map(\.kind), [.lost], "the notice is not in the chat, or is there twice")
        XCTAssertEqual(book.rows.map(\.kind), [.lost])
        // A hello whose position is not the lost numbers' says nothing.
        try custody.prepare(current: .bytes(file([], have: 9)), next: file([], have: 12))
        XCTAssertEqual(stored().count, 1)
    }

    func testSaveThatRaisesTheWipeOrOrdersTheEraseSettlesNothingAndAFileThatCannotBeToldIsRefused() throws {
        try open(["aa"])
        book.distrust()
        let one: [(Int64, String)] = [(1, "aa")]
        // A wipe, and the end of the pairing with the erase of its chat
        // owed from the same save ("remove and erase", "forget and delete
        // the chat"): the chat is erased, not settled.
        try custody.prepare(current: .bytes(file(one)), next: file([], wipe: 4))
        try custody.prepare(current: .bytes(file(one)), next: file([], paired: false, duties: [scope.assistant]))
        XCTAssertEqual(store.endings, 0, "a chat that is to be erased was settled")
        XCTAssertFalse(custody.takeEndedPairing())
        // A new file, a first pairing, a pairing that was only being made.
        try custody.prepare(current: .absent, next: file([], paired: false))
        try custody.prepare(current: .bytes(file([], paired: false)), next: file([], paired: false))
        XCTAssertEqual(store.endings, 0)
        // An item that is no row of the chat.
        XCTAssertTrue(book.read())
        try custody.prepare(current: .bytes(file([(1, "aa"), (2, "ee")])), next: file(one))
        XCTAssertEqual(stored().map(\.state), [.queued])
        XCTAssertEqual(custody.refusals, 0)
        // What cannot be read cannot be compared.
        XCTAssertThrowsError(try custody.prepare(current: .unreadable, next: file([])))
        XCTAssertThrowsError(try custody.prepare(current: .bytes(Array("garbage".utf8)), next: file([])))
        XCTAssertThrowsError(try custody.prepare(current: .bytes(file(one)), next: Array(#"{"v":2,"items":[]}"#.utf8)))
        XCTAssertEqual(custody.refusals, 3)
    }

    /// A save that ends the pairing and keeps its chat (a removal on the
    /// computer, "forget"): before it is written, every text of the
    /// pairing that was not answered says what is known about it from then
    /// on, and the assistant is one the phone keeps a chat of. When that
    /// cannot be written the save is refused, and nothing was changed.
    func testSaveThatEndsThePairingSaysWhatBecameOfItsTextsAndRemembersTheAssistantFirst() throws {
        try open(["aa", "bb", "cc", "dd", "ee"])
        // aa: on its way. bb: a draft the file holds (its change was not
        // saved). cc: a draft the file never had. dd: answered. ee: "not
        // sent", and the file holds it ("try again" was not saved).
        try store.setState(.draft, code: nil, itemID: "bb", scope: scope)
        try store.setState(.draft, code: nil, itemID: "cc", scope: scope)
        try store.setState(.accepted, code: nil, itemID: "dd", scope: scope)
        try store.setState(.refused, code: ChatRow.unsent, itemID: "ee", scope: scope)
        // A row of an earlier pairing with this assistant is archive: it
        // is not this save's to touch.
        var earlier = scope
        earlier.device = String(repeating: "e", count: 64)
        try store.add(ChatRow(
            localID: UUID().uuidString, scope: earlier, direction: .outgoing, number: nil, itemID: "aa", role: "user", kind: .text,
            text: "of an earlier pairing", sentAt: 0, state: .queued, code: nil))
        let held: [(Int64, String)] = [(1, "aa"), (2, "bb"), (3, "ee")]
        let before: [ChatRow.State] = [.queued, .draft, .draft, .accepted, .refused, .queued]

        custody.device = scope.device
        // The chat cannot be written: refused.
        store.failNextEndings(1)
        XCTAssertThrowsError(try custody.prepare(current: .bytes(file(held)), next: file([], paired: false))) {
            XCTAssertEqual($0 as? LinkCustody.Refusal, .chatNotWritten)
        }
        XCTAssertEqual(stored().map(\.state), before, "a refused save changed the chat")
        guard case .value(let none) = store.known() else { return XCTFail("the kept chats cannot be read") }
        XCTAssertTrue(none.isEmpty)
        XCTAssertFalse(custody.takeEndedPairing())
        XCTAssertEqual(custody.refusals, 1)

        try custody.prepare(current: .bytes(file(held)), next: file([], paired: false))
        XCTAssertEqual(stored().map(\.state), [.unknown, .unknown, .refused, .accepted, .unknown, .queued])
        XCTAssertEqual(stored().map(\.code), [nil, nil, ChatRow.unsent, nil, nil, nil])
        guard case .value(let known) = store.known() else { return XCTFail("the kept chats cannot be read") }
        XCTAssertEqual(known.map(\.assistant), [scope.assistant])
        XCTAssertEqual(known.map(\.name), ["Bree"])
        // What the book holds is not what is stored any more.
        XCTAssertFalse(book.loaded)
        XCTAssertTrue(custody.takeEndedPairing())
        XCTAssertFalse(custody.takeEndedPairing())
        XCTAssertEqual(custody.refusals, 1)

        // A pairing whose device key is gone (nothing was ever sent under
        // it) can still be ended: the assistant is remembered, and no row
        // of another pairing is touched.
        try store.erase(assistant: scope.assistant)
        try open(["ff"])
        custody.device = nil
        try custody.prepare(current: .bytes(file([(1, "ff")])), next: file([], paired: false))
        XCTAssertEqual(stored().map(\.state), [.queued])
        guard case .value(let again) = store.known() else { return XCTFail("the kept chats cannot be read") }
        XCTAssertEqual(again.map(\.assistant), [scope.assistant])
    }

    /// The storage the link is given: the chat first, and nothing reaches
    /// the link's file when the chat refused.
    func testStorageWritesTheChatFirstAndNothingWhenItCannot() throws {
        try open(["aa"])
        let disk = MemoryDisk()
        var storage = CustodyStorage(files: MemoryLinkStorage(disk: disk), custody: custody)
        try storage.save(.app, file([(1, "aa")]))
        XCTAssertEqual(disk.saves, 1)
        store.failNextStates(1)
        XCTAssertThrowsError(try storage.save(.app, file([])))
        XCTAssertEqual(disk.saves, 1, "the link's file was written although the chat could not be")
        XCTAssertEqual(LinkFileProbe.read(disk.load(.app))?.items.map(\.itemID), ["aa"])
        // The link's save fails after the chat was written: the row says
        // what became of the item, and the file still holds it.
        disk.failNextSaves(1)
        XCTAssertThrowsError(try storage.save(.app, file([])))
        XCTAssertEqual(stored().map(\.state), [.settled])
        XCTAssertEqual(LinkFileProbe.read(disk.load(.app))?.items.map(\.itemID), ["aa"])
        try storage.save(.app, file([]))
        XCTAssertEqual(disk.saves, 2)
    }
}
