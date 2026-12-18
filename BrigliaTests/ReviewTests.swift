import BrigliaLink
import XCTest

/// Checks added by the review of the first wiring slice (2026-11-16). Each
/// one fails on the link layer as it was before the review (commit
/// `3b6a4b7`), and each has a planted bug in `tools/break-test.py`.
final class ReviewTests: XCTestCase {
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

    private func offline() async {
        world.setOffline(true)
        world.dropConnections()
        await until("offline") { await self.phone.snapshot.relaysUp == 0 }
    }

    // MARK: F1, a row's state that could not be saved
    // (the case of two failed writes is in CorrectionTests: an item no
    // longer leaves the link's file before its row says what became of it)

    /// "Try again" handed the text to the link and neither change of the
    /// row was written; the app ends. At the next start the row is on its
    /// way, not "Not sent. Tap to try again" (a tap would send a second copy).
    func testUnsentRowWhoseItemTheLinkHoldsIsNotOfferedAgain() async throws {
        try await pair()
        await offline()
        phone.disk.failNextSaves(1)
        let id = try await phone.host.say("held")
        XCTAssertEqual(try onDisk().map(\.code), [ChatRow.unsent])
        phone.chat.failNextStates(2)
        try await phone.host.retry(localID: id)
        XCTAssertEqual(try onDisk().map(\.state), [.refused], "the test did not leave the row \"not sent\" on the disk")
        let held = await phone.snapshot.unanswered
        XCTAssertEqual(held, 1)

        await phone.restart()
        let rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.queued], "a text the link holds is offered for sending again")
        do {
            try await phone.host.retry(localID: id)
            XCTFail("a text the link holds was handed to it again")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .notReady)
        }
        world.setOffline(false)
        await phone.pass(seconds: 3)
        await phone.pass(seconds: 6)
        await until("the assistant took the text") { self.world.texts == ["held"] }
        await phone.pass(seconds: 6)
        XCTAssertEqual(world.texts.count, 1)
    }

    // MARK: F2, a row write with unknown outcome

    /// The row's write reported a failure and the row is there: the text
    /// goes on (it is not "not sent" now and sent by itself at the next
    /// start), and it is delivered once.
    func testTextWhoseRowWasWrittenAlthoughTheWriteFailedIsSentOnce() async throws {
        try await pair()
        phone.chat.failNextAdds(1, afterWriting: true)
        try await phone.host.say("written anyway")
        await until("the assistant took the text") { self.world.texts == ["written anyway"] }
        await until("acknowledged") { await self.outgoing(self.phone.rows).allSatisfy { $0.state == .accepted || $0.state == .settled } }
        await phone.restart()
        await phone.pass(seconds: 6)
        await phone.pass(seconds: 6)
        XCTAssertEqual(world.texts.count, 1)
        let rows = await phone.rows
        XCTAssertEqual(rows.count, 1)
    }

    /// The row's write reported a failure and the chat cannot be read
    /// back: the user is told "not sent". When the chat can be read and
    /// the row is there, it is "not sent" there too: it is never handed to
    /// the link behind the user's back, now or at the next start, and
    /// "try again" sends it once.
    ///
    /// And (round 3, F1) the connections the host closed meanwhile took
    /// the link's session with them: when the chat can be read again there
    /// is a new hub and a **new session**, and what a relay kept for the
    /// phone is neither shown nor acknowledged before that session's hello
    /// was answered. (With the old session still "reconciled", an entry
    /// from before a wipe on the computer would be shown and acknowledged
    /// before the computer could say that it was wiped.)
    func testTextWhoseRowMayHaveBeenWrittenIsNotSentBehindTheUsersBack() async throws {
        try await pair()
        await until("the pairing's publishes are done") { await self.phone.snapshot.waitingPublishes == 0 }
        let before = await phone.snapshot
        let device = try XCTUnwrap(before.device)
        let id = UUID().uuidString
        phone.chat.failNextAdds(1, afterWriting: true)
        phone.chat.setUnreadable(true)
        do {
            try await phone.host.say("not known", localID: id)
            XCTFail("a text was taken although its row could not be written or read back")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .storage)
        }
        // The host closed every connection itself (there is none while the
        // chat cannot be read). A hub the host ends reports nothing: the
        // link is told all the same, and its session is over.
        var snapshot = await phone.snapshot
        XCTAssertFalse(snapshot.chatLoaded, "the test did not make the chat unreadable")
        XCTAssertTrue(snapshot.relays.isEmpty, "the connections were kept while the chat could not be read")
        XCTAssertFalse(snapshot.reconciled, "the link kept its session although the host closed every connection")
        XCTAssertFalse(snapshot.opening)

        // While the phone has no connection the assistant writes something,
        // and then the computer goes off: the entry waits at the relay, and
        // nobody will answer a hello.
        func keptForThePhone() -> Set<String> {
            Set(world.act { room, _, _ in room.relay.storedEvents.filter { $0.tagValues("p").contains(device) }.map(\.id) })
        }
        let already = keptForThePhone()
        try world.act { _, assistant, now in
            try assistant.post("written while the phone was away", now: now)
            assistant.stop()
        }
        let kept = keptForThePhone().subtracting(already)
        XCTAssertEqual(kept.count, 1, "the test's entry is not kept at the relay")

        phone.chat.setUnreadable(false)
        await phone.pass(seconds: 1)
        var rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.refused], "the row that was written is not shown as not sent")
        XCTAssertEqual(outgoing(rows).map(\.code), [ChatRow.unsent])
        // Recovery without a restart: a new hub, and a new session.
        await until("connected again, a session being opened, and the relay's entry handed over") {
            await self.phone.pass(seconds: 2)
            let snapshot = await self.phone.snapshot
            return snapshot.relaysUp == 1 && snapshot.opening && !kept.isDisjoint(with: self.world.eventsHandedOver)
        }
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.sessions, before.sessions + 1, "recovery did not open a new session")
        XCTAssertFalse(snapshot.reconciled, "the session from before the connections were closed is still in use")
        // The relay handed over the entry it had kept, and no hello was
        // answered: nothing is shown, nothing is acknowledged.
        await never("an entry was shown before the new session was open") { await !self.incoming(self.phone.rows).isEmpty }
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.storedThrough, before.storedThrough, "an entry was acknowledged before the new session was open")

        // The computer is back: the session opens, the entry is shown.
        world.act { _, assistant, now in assistant.start(now: now) }
        await until("the new session is open and the entry is in the chat") {
            await self.phone.pass(seconds: 2)
            let snapshot = await self.phone.snapshot
            let rows = await self.phone.rows
            return snapshot.reconciled && self.incoming(rows).map(\.text) == ["written while the phone was away"]
        }

        await phone.pass(seconds: 6)
        await never("a text the user was told was not sent reached the assistant") { !self.world.texts.isEmpty }
        await phone.restart()
        await phone.pass(seconds: 6)
        await never("it reached the assistant at the next start") { !self.world.texts.isEmpty }

        // The interface still shows its own "not sent" for that text, under
        // the same id: sending it again is the row, not a second text.
        rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.localID), [id])
        try await phone.host.say("not known", localID: id)
        await phone.pass(seconds: 6)
        await until("the assistant took the text") { self.world.texts == ["not known"] }
        await phone.pass(seconds: 6)
        XCTAssertEqual(world.texts.count, 1)
        rows = await phone.rows
        XCTAssertEqual(outgoing(rows).count, 1, "the text is in the chat twice")
    }

    /// A text asked a second time under the id it already has in the chat
    /// is not a second text.
    func testTextAskedAgainUnderItsIdIsInTheChatOnce() async throws {
        try await pair()
        let id = UUID().uuidString
        try await phone.host.say("one", localID: id)
        try await phone.host.say("one", localID: id)
        await until("the assistant took the text") { self.world.texts == ["one"] }
        await phone.pass(seconds: 6)
        await phone.pass(seconds: 6)
        XCTAssertEqual(world.texts.count, 1, "the text was delivered twice")
        let rows = await phone.rows
        XCTAssertEqual(rows.count, 1, "the text is in the chat twice")
        XCTAssertEqual(rows.map(\.localID), [id])
    }

    // MARK: F3, a key save with unknown outcome

    /// A pairing is on its way; the code is read a second time and the
    /// save of the new key reports a failure after replacing the key. The
    /// phone must never be paired under a key that is not the stored one
    /// (after a restart it would be paired under a key the assistant
    /// never saw).
    func testKeySaveWithUnknownOutcomeNeverPairsUnderAnotherKey() async throws {
        await phone.host.start()
        world.setOffline(true)
        let code = try world.offer()
        try await phone.host.pair(payload: code)
        let first = phone.keys.current?.publicKey.hex
        phone.keys.setFailing(true, afterWriting: true)
        do {
            try await phone.host.pair(payload: code)
            XCTFail("a pairing went on although its key's save failed")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .key)
        }
        phone.keys.setFailing(false)
        XCTAssertNotEqual(phone.keys.current?.publicKey.hex, first, "the test did not replace the stored key")

        world.setOffline(false)
        for _ in 0..<8 { await phone.pass(seconds: 6) }
        await never("the phone is paired under a key that is not the stored one") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.device != self.phone.keys.current?.publicKey.hex
        }
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
        XCTAssertEqual(snapshot.device, phone.keys.current?.publicKey.hex, "the key in use is not the stored one")

        // And a pairing after that is an ordinary one.
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.device, phone.keys.current?.publicKey.hex)
        XCTAssertEqual(snapshot.device, world.device?.key.hex)
    }

    // MARK: F4, what the interface asks of the host

    /// A text typed for one assistant, and "forget" meant for one, do
    /// nothing to another pairing.
    func testTextOrForgetForAnotherAssistantDoesNothing() async throws {
        try await pair()
        let other = String(repeating: "ab", count: 32)
        let here = try await scope()
        do {
            try await phone.host.say("for another", scope: ChatScope(assistant: other, device: here.device, wipe: here.wipe))
            XCTFail("a text typed for another assistant was taken")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .notReady)
        }
        var rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)
        let untouched = await phone.host.forget(expected: other)
        XCTAssertEqual(untouched, .unchanged)
        let phase = await phone.snapshot.phase
        XCTAssertEqual(phase, .paired, "\"forget\" meant for another assistant ended this pairing")
        await never("the text reached the assistant") { !self.world.texts.isEmpty }

        try await phone.host.say("for this one", scope: here)
        await until("the assistant took the text") { self.world.texts == ["for this one"] }
        rows = await phone.rows
        XCTAssertEqual(rows.count, 1)
        let ended = await phone.host.forget(expected: assistant)
        XCTAssertEqual(ended, .ended)
    }

    /// What is asked of the host is done in the order it was asked, also
    /// when the first piece of work is slow.
    func testWorkIsDoneInTheOrderItWasAsked() async {
        actor Log {
            var seen: [Int] = []
            func add(_ number: Int) { seen.append(number) }
        }
        let log = Log()
        let tasks = SerialTasks()
        tasks.add {
            try? await Task.sleep(nanoseconds: 50_000_000)
            await log.add(0)
        }
        for number in 1...20 { tasks.add { await log.add(number) } }
        await until("all of it was done") { await log.seen.count == 21 }
        let seen = await log.seen
        XCTAssertEqual(seen, Array(0...20))
    }

    // MARK: F6, a host that was stopped

    /// After `stop` a host does nothing more: it takes no text, pairs with
    /// nothing, forgets nothing, and is not started again.
    func testStoppedHostDoesNothing() async throws {
        try await pair()
        let id = try await phone.host.say("before the end")
        await until("the assistant took the text") { self.world.texts == ["before the end"] }
        // Something is on its way to the phone as the app ends.
        try world.act { _, assistant, now in try assistant.post("said as the app ended", now: now) }
        await phone.host.stop()
        let opened = world.everOpened
        // What the phone sent before it stopped has been taken by now
        // (everything the relay and the assistant had to do is done).
        let acknowledged = world.act { _, assistant, _ in assistant.devices.first?.acknowledged }
        let kept = await phone.rows
        do {
            try await phone.host.say("after the end")
            XCTFail("a stopped host took a text")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .notReady)
        }
        do {
            try await phone.host.pair(payload: try world.offer())
            XCTFail("a stopped host took a pairing code")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .notReady)
        }
        let outcome = await phone.host.forget()
        XCTAssertEqual(outcome, .unchanged)
        // "Try again", the app coming to the foreground, time passing.
        do {
            try await phone.host.retry(localID: id)
            XCTFail("a stopped host took a text to send again")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .notReady)
        }
        await phone.host.foreground()
        await phone.host.start()
        await phone.host.tick()
        world.clock.advance(seconds: 30)
        await phone.host.tick()
        await never("a stopped host dialled a relay") { self.world.everOpened != opened }
        // What the relays still had for it is not stored and not
        // acknowledged. (This does not single out the guard in `take`: a
        // stopped host has no hub either, and what an ended hub's sockets
        // report is dropped by its number.)
        await never("a stopped host stored or acknowledged something") {
            let rows = await self.phone.rows
            return rows != kept || self.world.act { _, assistant, _ in assistant.devices.first?.acknowledged } != acknowledged
        }
        XCTAssertEqual(try onDisk().map(\.text), ["before the end"])
        XCTAssertEqual(phone.keys.saves, 1)
    }
}
