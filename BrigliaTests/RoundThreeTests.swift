import BrigliaLink
import XCTest

/// Checks of correction round 3 (Codex's review of the earlier revision: F1 to F4,
/// and what the mechanical lists of `tools/enumerate.py` turned up). Each
/// has a planted bug in `tools/break-test.py`, or is said to be a control.
///
/// Everything in this file compiles against the link layer as it was at
/// `2b93cae` as well (the old-code evidence runs it there). The checks
/// that need something this round added (the composer in `ChatFront`, a
/// directory flush that can be made to fail, the hub's knowledge of a
/// reading pause) are in `RoundThreeSeamTests`. F1's check is the extended
/// `ReviewTests.testTextWhoseRowMayHaveBeenWrittenIsNotSentBehindTheUsersBack`;
/// F2's hub-level check is in `StoreAndHubTests`.
final class RoundThreeTests: XCTestCase {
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

    private func pair(bothRelays: Bool = false) async throws {
        await phone.host.start()
        let code = try bothRelays ? world.offerNamingBothRelays() : world.offer()
        try await phone.host.pair(payload: code)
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

    /// Every row the disk has for the assistant, whatever chat it is of.
    private func stored() throws -> [ChatRow] {
        guard case .value(let rows) = phone.chat.rows(of: assistant) else { throw TestFailure.injected }
        return rows
    }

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

    /// Runs what waits for the interface's thread until nothing more comes
    /// (the reports of a session that is just opening trickle in).
    private func quiet(_ hop: ManualHop) async {
        var still = 0
        while still < 4 {
            if hop.count > 0 {
                hop.run()
                still = 0
            } else {
                still += 1
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    /// Waits until the phone has applied a wipe and erased its chat.
    private func wiped(from before: ChatScope, passingTime: Bool = true) async {
        await until("the wipe was applied and the chat erased") {
            if passingTime { await self.phone.pass(seconds: 1) } else { await self.phone.host.tick() }
            let snapshot = await self.phone.snapshot
            return snapshot.scope != nil && snapshot.scope != before && !snapshot.mustErase
        }
    }

    // MARK: F2, a copy a relay still holds goes with its session

    /// Codex's two-relay trace, through the host. Relay A says OK to the
    /// text's wrap (the publish is done, the hub's ticket ends). Relay B
    /// answers `auth-required:`; its session keeps the wrap to transmit
    /// it once more when the authentication succeeds, and that takes a
    /// while. Meanwhile the phone's session ends: the computer was wiped
    /// (the chat is erased), or a new session is simply opened. When B's
    /// authentication then succeeds, the old wrap is **not** transmitted
    /// again: what the phone handed out for a session, or for a chat that
    /// is erased, is taken back wherever a copy is left.
    func testCopyARelayKeepsAfterAnotherSaidOKIsWithdrawnWithItsSession() async throws {
        for wipe in [true, false] {
            world = TestWorld(clock: ManualClock())
            phone = TestPhone(world: world)
            let hand = HandRelay()
            world.hand = hand
            try await pair(bothRelays: true)
            await until("both relays are connected and the pairing's publishes are done") {
                let snapshot = await self.phone.snapshot
                return snapshot.relaysUp == 2 && snapshot.waitingPublishes == 0
            }
            // From here the second relay says only what the test makes it
            // say. It asks the phone to authenticate, and does not answer.
            hand.acceptsPublishes = false
            hand.say(#"["AUTH","challenge-of-the-second-relay"]"#)
            await until("the phone answered the request to authenticate") { hand.authentications.count == 1 }
            let authentication = try HandRelay.eventID(in: hand.authentications[0])
            let before = try await scope()
            let published = hand.events.count

            try await phone.host.say("typed in the session that ends")
            await until("the second relay was handed the text's wrap") { hand.events.count > published }
            let wrap = try HandRelay.eventID(in: hand.events[published])
            await until("the first relay said OK and the assistant took the text") {
                let waiting = await self.phone.snapshot.waitingPublishes
                return self.world.texts == ["typed in the session that ends"] && waiting == 0
            }
            // The second relay wants the authentication first.
            hand.say(#"["OK","\#(wrap)",false,"auth-required: authenticate first"]"#)
            hand.settle()

            if wipe {
                try world.act { _, assistant, now in try assistant.wipe(now: now) }
                // No time passes: nothing the hub was handed has timed out.
                await wiped(from: before, passingTime: false)
            } else {
                // The session ends without a wipe: a new one is opened.
                let sessions = await phone.snapshot.sessions
                await phone.host.background()
                await phone.host.foreground()
                let after = await phone.snapshot.sessions
                XCTAssertEqual(after, sessions + 1, "the test did not end the session")
            }
            // Only now does the second relay accept the authentication.
            hand.say(#"["OK","\#(authentication)",true,""]"#)
            hand.settle()
            await phone.host.tick()
            await never("a text's wrap was transmitted again after its session ended (wipe: \(wipe))") {
                hand.events.filter { (try? HandRelay.eventID(in: $0)) == wrap }.count != 1
            }
            XCTAssertEqual(hand.connections, 1, "the test's second relay lost its connection (wipe: \(wipe))")
            await phone.host.stop()
        }
    }

    // MARK: F3, what the interface is told about a chat it has left

    /// Codex's order: a text of chat S0 was refused by the host and the
    /// answer is still on its way to the interface; the computer is wiped
    /// and the interface hears of chat S1 (what it held for S0 is gone);
    /// then the host stops knowing which chat there is (its storage
    /// cannot be read); and only then does the answer about the S0 text
    /// arrive. It is not let in: "not known right now" does not stand for
    /// a chat that was left before. What belongs to the last chat the host
    /// did know is still held, as before.
    func testAnswerAboutATextOfAChatThatWasLeftIsNotLetInWhileTheHostDoesNotKnow() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        // (Third slice) the computer's state, which the phone reads by
        // itself, is read before the reports are made quiet.
        await until("the computer's state was read") { await self.phone.snapshot.remote.state != nil }
        await quiet(hop)
        let before = try XCTUnwrap(front.scope)
        phone.chat.failNextAdds(1)
        front.send("typed before the wipe")
        await done(front)
        // What waits for the interface now is the answer "not taken", and
        // nothing else (a report of the host among it would be applied out
        // of its order below).
        XCTAssertEqual(hop.count, 1, "the test does not have exactly the refusal on its way")
        let early = (0..<hop.count).map { _ in hop.take(0) }

        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        await wiped(from: before)
        await pairedAndReconciled()
        await until("the computer's state was read in the new chat") {
            let snapshot = await self.phone.snapshot
            return snapshot.remote.state != nil && snapshot.remote.scope == snapshot.scope
        }
        await quiet(hop)
        let after = try XCTUnwrap(front.scope)
        XCTAssertNotEqual(after, before)
        XCTAssertEqual(front.heldCount, 0)
        // A text of the chat after the wipe is refused too, and its answer
        // is on its way as well.
        phone.chat.failNextAdds(1)
        front.send("typed after the wipe")
        await done(front)
        XCTAssertEqual(hop.count, 1, "the test does not have exactly the second refusal on its way")
        let late = (0..<hop.count).map { _ in hop.take(0) }

        // The host stops knowing which chat there is.
        await phone.host.background()
        phone.disk.failNextSaves(1, thenUnreadable: true)
        await phone.host.foreground()
        hop.run()
        XCTAssertTrue(front.snapshot.indeterminate, "the test did not make the storage unreadable")
        XCTAssertNil(front.scope)

        // The answer about the text of the chat before the wipe arrives.
        early.forEach { $0() }
        hop.run()
        XCTAssertEqual(front.heldCount, 0, "a text typed before the wipe is in memory again after it")
        XCTAssertTrue(front.extras.isEmpty)
        // The answer about the text of the chat the host last knew is
        // kept, unseen, for when the host knows again.
        late.forEach { $0() }
        hop.run()
        XCTAssertEqual(front.heldCount, 1, "a text of the chat that merely cannot be read right now was dropped")
        XCTAssertTrue(front.extras.isEmpty)

        phone.disk.setUnreadable(false)
        await phone.pass(seconds: 6)
        await pairedAndReconciled()
        hop.run()
        XCTAssertEqual(front.scope, after)
        XCTAssertEqual(front.extras.map(\.text), ["typed after the wipe"])
        await phone.pass(seconds: 6)
        await never("a text was sent by itself") { !self.world.texts.isEmpty }
    }

    /// The interface's side has a lifetime: when its host is stopped,
    /// nothing is held for it any more, whichever reaches the interface
    /// first, the host's last word or the answer "your text was not taken".
    func testFrontOfAStoppedHostHoldsNothing() async throws {
        for stopFirst in [false, true] {
            world = TestWorld(clock: ManualClock())
            phone = TestPhone(world: world)
            let hop = ManualHop()
            let front = phone.front(hop)
            try await pair()
            hop.run()
            phone.chat.failNextAdds(1)
            if stopFirst {
                await phone.host.stop()
                // The interface has not heard of it yet: a text is sent.
                front.send("typed as the app ended")
                await done(front)
            } else {
                front.send("typed as the app ended")
                await done(front)
                XCTAssertGreaterThan(hop.count, 0, "the test has no refusal on its way")
                await phone.host.stop()
            }
            hop.run()
            XCTAssertEqual(front.heldCount, 0, "a front whose host was stopped holds a text (stop first: \(stopFirst))")
            XCTAssertTrue(front.extras.isEmpty)
            XCTAssertNil(front.send("after the end"), "a front whose host was stopped took a text (stop first: \(stopFirst))")
            await done(front)
            hop.run()
            XCTAssertEqual(front.heldCount, 0, "stop first: \(stopFirst)")
            // Nor does it say what the host said last: paired, reachable.
            XCTAssertTrue(front.snapshot.indeterminate, "a front whose host was stopped still says what the host said last")
            XCTAssertEqual(front.snapshot.phase, .idle)
            XCTAssertEqual(front.snapshot.relaysUp, 0)
            XCTAssertTrue(front.known.isEmpty)
            XCTAssertNil(front.shelf)
        }
    }

    // MARK: F4's family, a mark that a failure after writing must not change

    /// A row as an earlier run of the app would have left it on the disk.
    private func plant(_ text: String, item: String, state: ChatRow.State) async throws -> String {
        let scope = try await scope()
        let id = UUID().uuidString
        try phone.chat.add(ChatRow(
            localID: id, scope: scope, direction: .outgoing, number: nil, itemID: item, role: "user", kind: .text, text: text,
            sentAt: world.clock.now().milliseconds, state: state, code: nil))
        return id
    }

    /// A text of unknown outcome ("may not have been delivered") keeps
    /// saying so until the link's file holds it again. Sending it again
    /// writes a new item id first; when that write reports a failure after
    /// writing, when the link cannot save the new item, or when the app
    /// ends in between, the row does not become "not sent" (which would
    /// say that it never left the phone: it may have).
    func testTextOfUnknownOutcomeSaysSoUntilTheLinkHasItAgain() async throws {
        try await pair()
        let old = "0f0e0d0c0b0a0908"
        let id = try await plant("where did it go", item: old, state: .queued)
        await phone.restart()
        await phone.pass(seconds: 6)
        await pairedAndReconciled()
        var rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.unknown], "the test's row is not of unknown outcome")
        await offline()

        // 1. The new id is written, and the write reports a failure.
        phone.chat.failNextResubmits(1, afterWriting: true)
        do {
            try await phone.host.retry(localID: id)
            XCTFail("a text was handed to the link although its row's write reported a failure")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .storage)
        }
        rows = await phone.rows
        var disk = outgoing(try stored())
        XCTAssertEqual(outgoing(rows).map(\.state), [.unknown], "a failed write changed what the row says")
        XCTAssertEqual(disk.map(\.state), [.unknown], "a failed write turned \"may have been delivered\" into something else on the disk")
        XCTAssertEqual(outgoing(rows).map(\.itemID), disk.map(\.itemID), "memory and the disk name different items for the row")
        var held = await phone.snapshot.unanswered
        XCTAssertEqual(held, 0, "something was handed to the link")
        await phone.restart()
        rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.unknown], "after a restart the row says something else than \"not known\"")

        // 2. The link cannot save the new item.
        phone.disk.failNextSaves(1)
        try await phone.host.retry(localID: id)
        rows = await phone.rows
        disk = outgoing(try stored())
        XCTAssertEqual(outgoing(rows).map(\.state), [.unknown], "a text that may have been delivered says \"not sent\" after a submission that did not leave")
        XCTAssertEqual(disk.map(\.state), [.unknown])
        held = await phone.snapshot.unanswered
        XCTAssertEqual(held, 0)

        // 3. The link takes the new item, the row's "on its way" cannot be
        // written, and the app ends.
        phone.chat.failNextStates(1)
        try await phone.host.retry(localID: id)
        held = await phone.snapshot.unanswered
        XCTAssertEqual(held, 1, "the link did not take the text")
        disk = outgoing(try stored())
        XCTAssertEqual(disk.map(\.state), [.unknown], "the test did not keep the row's change from the disk")
        XCTAssertNotEqual(disk.map(\.itemID), [old], "the new item id is not on the disk")
        await phone.restart()
        rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.queued], "a row whose new item the link holds is not shown as on its way")
        held = await phone.snapshot.unanswered
        XCTAssertEqual(held, 1, "the text was handed to the link a second time")

        world.setOffline(false)
        await phone.pass(seconds: 3)
        await phone.pass(seconds: 6)
        await until("the assistant took the text") { self.world.texts == ["where did it go"] }
        XCTAssertNotEqual(world.textIDs, [old], "a text of unknown outcome was sent again under its old id")
        await until("answered") { await self.computerHas(self.phone.rows) }
        await phone.pass(seconds: 6)
        XCTAssertEqual(world.texts.count, 1)
        held = await phone.snapshot.unanswered
        XCTAssertEqual(held, 0)
        rows = await phone.rows
        XCTAssertEqual(rows.map(\.localID), [id], "the text is in the chat twice")
    }

    /// A write of the link's file that fails may leave its own copy beside
    /// the file (the removal of that copy is not checked). It is removed
    /// in the same run, and not only at the next start.
    func testCopyLeftByAWriteThatFailedIsRemovedInTheSameRun() async throws {
        try await pair()
        await offline()
        phone.disk.failNextSaves(1)
        phone.disk.leaveCopy()
        try await phone.host.say("held back")
        let rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.code), [ChatRow.unsent], "the test's write of the link's file did not fail")
        await phone.pass(seconds: 1)
        XCTAssertTrue(phone.disk.copies.isEmpty, "what a failed write left beside the link's file stays until the next start")
    }

    // MARK: Rows of the tables that had no check (controls: the guards were there)

    /// A row's terminal state is written and the write reports a failure
    /// (it failed after writing). The safe side: the row says what became
    /// of the text, the link still holds the item (its save was refused),
    /// a restart sends nothing as a new text, and the item leaves when the
    /// assistant answers the resend.
    func testAnswerWhoseRowWriteFailedAfterWritingIsOnTheDiskAndNothingGoesTwice() async throws {
        try await pair()
        phone.chat.failNextStates(2, afterWriting: true)
        try await phone.host.say("once")
        await until("the assistant took the text") { self.world.texts == ["once"] }
        await until("the link's save was refused") { await self.phone.snapshot.custodyRefusals >= 1 }
        var held = await phone.snapshot.unanswered
        XCTAssertEqual(held, 1, "the link's file let the text go although the row's write reported a failure")
        XCTAssertTrue(computerHas(try stored()), "the test's write did not reach the disk")
        await phone.restart()
        var rows = await phone.rows
        XCTAssertTrue(computerHas(rows), "after a restart the row does not say what was written")
        held = await phone.snapshot.unanswered
        XCTAssertEqual(held, 1, "the text was handed to the link a second time, or let go without an answer")
        await until("the link let the text go") {
            await self.phone.pass(seconds: 6)
            return await self.phone.snapshot.unanswered == 0
        }
        XCTAssertEqual(world.texts.count, 1, "the text was delivered twice")
        rows = await phone.rows
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(computerHas(rows))
    }

    /// A pairing code is read while an earlier pairing is on its way, and
    /// the new pairing fails after the store was erased and before a new
    /// key is made (what an interrupted write left cannot be removed).
    /// Nothing of the earlier attempt changed: the same key, the same
    /// chat, no row (an attempt has none), and it is completed under the
    /// key it was asked with. The copy is removed later by the host.
    func testPairingRefusedAfterTheStoreWasErasedChangesNeitherKeyNorChat() async throws {
        await phone.host.start()
        world.act { _, assistant, _ in assistant.stop() }
        let code = try world.offer()
        try await phone.host.pair(payload: code)
        let before = await phone.snapshot
        XCTAssertEqual(before.phase, .pairing)
        XCTAssertNotNil(before.scope)
        let key = try XCTUnwrap(phone.keys.current?.publicKey.hex)

        phone.disk.leaveCopy()
        phone.disk.failNextSweeps(1)
        do {
            try await phone.host.pair(payload: code)
            XCTFail("a pairing was begun with a copy of the link's file left behind")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .storage)
        }
        var snapshot = await phone.snapshot
        XCTAssertEqual(phone.keys.saves, 1, "a key was made for a pairing that was refused")
        XCTAssertEqual(phone.keys.current?.publicKey.hex, key)
        XCTAssertEqual(snapshot.phase, .pairing)
        XCTAssertEqual(snapshot.scope, before.scope, "a pairing that was refused changed the chat of the one on its way")
        XCTAssertTrue(try stored().isEmpty)
        XCTAssertEqual(phone.disk.copies.count, 1, "the test's sweep did not fail")
        await phone.pass(seconds: 1)
        XCTAssertTrue(phone.disk.copies.isEmpty, "the copy was not removed later")

        world.act { _, assistant, now in assistant.start(now: now) }
        await until("the pairing that was on its way is completed") {
            await self.phone.pass(seconds: 2)
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.device, key)
        XCTAssertEqual(world.device?.key.hex, key, "the assistant paired another key than the one the request was made with")
        XCTAssertEqual(snapshot.scope, before.scope)
    }

    /// A wipe is known and its erase is still owed (the store cannot be
    /// written right now). The chat on the screen is the new one already,
    /// and it is empty: the old rows are in the store, unread. What is
    /// typed then is typed in the new chat: the host takes nothing while
    /// the erase is owed, the text is held as not sent for the new chat,
    /// and the erase, done later by the host itself, does not take it (it
    /// erases the old rows; the chat does not change a second time).
    func testTextTypedWhileAnEraseIsOwedBelongsToTheChatAfterIt() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        try await phone.host.say("before the wipe")
        await until("answered") { await self.computerHas(self.phone.rows) }
        hop.run()
        let before = try XCTUnwrap(front.scope)
        phone.chat.failNextErases(2)
        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        await until("the wipe is known and its erase is owed") {
            await self.phone.host.tick()
            let snapshot = await self.phone.snapshot
            return snapshot.mustErase && snapshot.scope != nil && snapshot.scope != before
        }
        hop.run()
        let during = try XCTUnwrap(front.scope)
        XCTAssertNotEqual(during, before)
        XCTAssertTrue(front.rows.isEmpty, "rows of the chat before the wipe are shown while its erase is owed")
        XCTAssertEqual(try stored().map(\.scope), [before], "the test's old row is not in the store any more")

        let id = try XCTUnwrap(front.send("typed while the erase was owed"))
        await done(front)
        hop.run()
        XCTAssertEqual(front.extras.map(\.text), ["typed while the erase was owed"])
        XCTAssertEqual(try stored().map(\.scope), [before], "a row was written while an erase was owed")
        let held = await phone.snapshot.unanswered
        XCTAssertEqual(held, 0, "a text was handed to the link while an erase was owed")

        await until("the erase was done and a session is open again") {
            await self.phone.pass(seconds: 2)
            let snapshot = await self.phone.snapshot
            return !snapshot.mustErase && snapshot.reconciled
        }
        hop.run()
        XCTAssertEqual(front.scope, during, "the chat changed again when the erase that was owed was done")
        XCTAssertTrue(try stored().isEmpty, "the rows of the chat before the wipe were not erased")
        XCTAssertEqual(front.extras.map(\.text), ["typed while the erase was owed"], "what was typed in the new chat went with the old chat's erase")
        front.retry(id)
        await done(front)
        await until("the assistant took the text") { self.world.texts == ["before the wipe", "typed while the erase was owed"] }
        hop.run()
        XCTAssertTrue(front.extras.isEmpty)
        XCTAssertEqual(front.rows.map(\.text), ["typed while the erase was owed"])
    }
}
