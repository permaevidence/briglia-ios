import BrigliaLink
import XCTest

/// The app's link layer (`PhoneHost`, `RelayHub`, the stores) against the
/// assistant's end of BrigliaLink through a relay in memory. No socket, no
/// timer: the test moves the clock. What these tests are after is what the
/// official app must never do: lose a message, show one twice, or say
/// "sent" or "stored" when it was not.
final class LinkLayerTests: XCTestCase {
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

    /// Pairs the phone with the assistant and waits for the first session.
    private func pair() async throws {
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("paired and reconciled") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
    }

    private func outgoing(_ rows: [ChatRow]) -> [ChatRow] { rows.filter { $0.direction == .outgoing } }
    private func incoming(_ rows: [ChatRow]) -> [ChatRow] { rows.filter { $0.direction == .incoming } }

    private func scope() async throws -> ChatScope {
        let snapshot = await phone.snapshot
        return try XCTUnwrap(snapshot.scope)
    }

    /// Every text the user sent is with the computer: the assistant said
    /// it took it (`accepted`), or its counter has passed it (`settled`).
    /// Which of the two depends on whether a session was open when the
    /// assistant answered; both are shown as received.
    private func computerHas(_ rows: [ChatRow]) -> Bool {
        let states = outgoing(rows).map(\.state)
        return !states.isEmpty && states.allSatisfy { $0 == .accepted || $0 == .settled }
    }

    /// A row as an earlier run of the app would have left it on the disk.
    private func plant(_ text: String, item: String, state: ChatRow.State) async throws -> String {
        let scope = try await scope()
        let id = UUID().uuidString
        try phone.chat.add(ChatRow(
            localID: id, scope: scope, direction: .outgoing, number: nil, itemID: item, role: "user", kind: .text, text: text,
            sentAt: world.clock.now().milliseconds, state: state, code: nil))
        return id
    }

    private func reconciled() async {
        await until("a session is reconciled") { await self.phone.snapshot.reconciled }
    }

    // MARK: The exchange

    func testPairingAndExchange() async throws {
        try await pair()
        let snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.assistantName, "Bree")
        XCTAssertEqual(world.device?.name, "Test iPhone")
        XCTAssertEqual(snapshot.device, world.device?.key.hex, "the assistant paired another key than the phone's")
        XCTAssertEqual(phone.keys.saves, 1, "a pairing has one new key, saved once")

        world.act { _, assistant, _ in assistant.echo = true }
        try await phone.host.say("hello")
        await until("the assistant took the text") { self.world.texts == ["hello"] }
        await until("the text is acknowledged and the answer shown") {
            let rows = await self.phone.rows
            return self.outgoing(rows).map(\.state) == [.accepted] && self.incoming(rows).map(\.text) == ["Echo: hello"]
        }
        let rows = await phone.rows
        XCTAssertEqual(rows.map(\.text), ["hello", "Echo: hello"])
        // The row carries the id the link gave the item (the host chose it).
        XCTAssertEqual(outgoing(rows).map(\.itemID), world.textIDs)
        XCTAssertEqual(incoming(rows).map(\.role), ["assistant"])
        // The interface was told what the host holds.
        await until("the interface has the rows") { self.phone.recorder.rows == rows }
        // What was stored is acknowledged to the assistant.
        await until("the assistant has the acknowledgement") { self.world.device?.acknowledged == 1 }
        let after = await phone.snapshot
        XCTAssertEqual(after.unanswered, 0)
        XCTAssertEqual(after.storedThrough, 1)
        // The relay was asked to forget the wraps the phone has dealt with.
        let device = try XCTUnwrap(after.device)
        XCTAssertGreaterThan(world.act { room, _, _ in room.relay.storedEvents.filter { $0.tagValues("p").contains(device) }.count }, 0)
        await phone.pass(seconds: 6)
        await until("the phone's wraps are deleted at the relay") {
            // (Slice 3, round 1) time passes here: the reading of the
            // computer's state that Briglia's answer asks for goes out during
            // the pass above (its spacing is measured from the last send), and
            // the deletion of its answer's wrap is flushed after the hub's
            // deletion delay on the host's clock, as for every wrap.
            await self.phone.pass(seconds: 1)
            return self.world.act { room, _, _ in room.relay.storedEvents.filter { $0.tagValues("p").contains(device) }.count } == 0
        }
        XCTAssertTrue(phone.recorder.problems.isEmpty, "\(phone.recorder.problems)")
    }

    func testRelayThatRequiresAuthentication() async throws {
        // The assistant connects again too, so that it is asked to
        // authenticate like the phone.
        world.act { room, assistant, now in
            room.relay.faults.requireAuth = true
            assistant.stop()
            assistant.start(now: now)
        }
        try await pair()
        try await phone.host.say("behind NIP-42")
        await until("the assistant took the text") { self.world.texts == ["behind NIP-42"] }
        await until("acknowledged") { await self.computerHas(self.phone.rows) }
    }

    func testTextIsOrdinaryTextWhateverItSays() async throws {
        try await pair()
        try await phone.host.say("/stop")
        await until("the assistant took it as a text") { self.world.texts == ["/stop"] }
    }

    // MARK: Saves that fail

    /// An entry of the assistant that could not be stored is not
    /// acknowledged, comes again, and is in the chat once.
    func testEntryThatCouldNotBeStoredIsNotAcknowledgedAndComesAgain() async throws {
        try await pair()
        // The chat cannot take the entry for as long as the test says so
        // (the session that follows a failed store brings the entry again
        // at once: it must fail again, or the test would not see it).
        phone.chat.failNextAdds(1_000)
        try world.act { _, assistant, now in try assistant.post("one", now: now) }
        await until("the failed store is reported") { self.phone.recorder.problems.contains("an entry could not be stored") }
        await phone.pass(seconds: 6)
        await never("an entry that was not stored was acknowledged") { (self.world.device?.acknowledged ?? 0) > 0 }
        var rows = await phone.rows
        XCTAssertTrue(incoming(rows).isEmpty, "an entry that was not stored is shown")
        let stored = await phone.snapshot.storedThrough
        XCTAssertEqual(stored, 0)
        phone.chat.failNextAdds(0)

        // The link started again from its file: the next session brings it.
        await phone.pass(seconds: 6)
        await until("the entry is stored") { await self.incoming(self.phone.rows).map(\.text) == ["one"] }
        await until("and acknowledged") { self.world.device?.acknowledged == 1 }
        rows = await phone.rows
        XCTAssertEqual(incoming(rows).count, 1)
        // On the disk too, once.
        guard case .value(let disk) = phone.chat.rows(of: world.act { _, assistant, _ in assistant.publicKey.hex }) else {
            return XCTFail("the chat cannot be read")
        }
        XCTAssertEqual(disk.map(\.text), ["one"])
    }

    /// A text whose row could not be written is refused: nothing is in the
    /// chat, nothing in the link, nothing reaches the assistant.
    func testTextIsRefusedWhenTheChatCannotBeWritten() async throws {
        try await pair()
        phone.chat.failNextAdds(1)
        do {
            try await phone.host.say("lost?")
            XCTFail("a text was taken although its row could not be written")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .storage)
        }
        let rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)
        let unanswered = await phone.snapshot.unanswered
        XCTAssertEqual(unanswered, 0)
        await never("the refused text reached the assistant") { !self.world.texts.isEmpty }
    }

    /// The link could not save the text (and the file is as it was): the
    /// row says "not sent", nothing leaves, and "try again" sends it once.
    func testTextTheLinkCouldNotSaveIsNotSentAndRetrySendsItOnce() async throws {
        try await pair()
        phone.disk.failNextSaves(1)
        let id = try await phone.host.say("second try")
        var rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.refused])
        XCTAssertEqual(outgoing(rows).map(\.code), [PhoneHost.unsent])
        await never("a text the link did not save reached the assistant") { !self.world.texts.isEmpty }

        try await phone.host.retry(localID: id)
        await until("the assistant took the text") { self.world.texts == ["second try"] }
        await until("acknowledged") { await self.computerHas(self.phone.rows) }
        rows = await phone.rows
        XCTAssertEqual(rows.count, 1, "the retried text is in the chat twice")
        await phone.pass(seconds: 6)
        await never("the text was delivered twice") { self.world.texts.count > 1 }
    }

    /// The save reported a failure and the file has the text all the same:
    /// it is queued (not shown as "not sent"), and delivered once.
    func testSaveThatFailedAfterWritingLeavesTheTextQueued() async throws {
        try await pair()
        phone.disk.failNextSaves(1, afterWriting: true)
        try await phone.host.say("written anyway")
        let rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.queued])
        // The link started again from its file; the next session sends it.
        await phone.pass(seconds: 6)
        await until("the assistant took the text") { self.world.texts == ["written anyway"] }
        await until("acknowledged") { await self.computerHas(self.phone.rows) }
        await phone.pass(seconds: 6)
        XCTAssertEqual(world.texts.count, 1)
    }

    /// The save reported a failure and the file cannot be read back: not
    /// known yet. No relay connection is kept; when the file can be read,
    /// the file decides, and the text is delivered once either way.
    func testSaveWithUnknownOutcomeIsSettledFromTheFile() async throws {
        for written in [true, false] {
            world = TestWorld(clock: ManualClock())
            phone = TestPhone(world: world)
            try await pair()
            phone.disk.failNextSaves(1, afterWriting: written, thenUnreadable: true)
            try await phone.host.say("unknown \(written)")
            var snapshot = await phone.snapshot
            XCTAssertTrue(snapshot.indeterminate)
            XCTAssertEqual(snapshot.relaysUp, 0, "connections were kept while the pairing was not known")
            await until("the connections are closed") { self.world.connections == 0 }
            var rows = await phone.rows
            XCTAssertEqual(outgoing(rows).map(\.state), [.draft], "written: \(written)")
            // Nothing can be sent meanwhile, and nothing is written for it.
            do {
                try await phone.host.say("meanwhile")
                XCTFail("a text was taken while the link's file could not be read")
            } catch let refusal as PhoneHost.Refusal {
                XCTAssertEqual(refusal, .unreadable)
            }
            await phone.pass(seconds: 2)
            XCTAssertEqual(world.connections, 0, "a relay was dialled while the file could not be read")

            phone.disk.setUnreadable(false)
            await phone.pass(seconds: 6)
            if !written {
                // The file never had it: the text is not sent by itself. It
                // says "not sent", and a tap sends it.
                await phone.pass(seconds: 6)
                rows = await phone.rows
                XCTAssertEqual(outgoing(rows).map(\.state), [.refused])
                XCTAssertEqual(outgoing(rows).map(\.code), [ChatRow.unsent])
                XCTAssertTrue(world.texts.isEmpty, "a text the link never had was sent by itself")
                try await phone.host.retry(localID: rows[0].localID)
            }
            await until("the assistant took the text (written: \(written))") { self.world.texts == ["unknown \(written)"] }
            await until("acknowledged") { await self.computerHas(self.phone.rows) }
            rows = await phone.rows
            XCTAssertEqual(rows.count, 1)
            snapshot = await phone.snapshot
            XCTAssertFalse(snapshot.indeterminate)
            await phone.pass(seconds: 6)
            XCTAssertEqual(world.texts.count, 1, "delivered twice (written: \(written))")
            await phone.host.stop()
        }
    }

    /// The assistant could not save the text: it says so, the phone sends
    /// it again, and it is accepted once.
    func testTextTheAssistantCouldNotSaveIsSentAgain() async throws {
        try await pair()
        world.act { _, assistant, _ in assistant.failNextCarriers = 1 }
        try await phone.host.say("please keep this")
        await never("accepted although the assistant did not save it") {
            await self.computerHas(self.phone.rows)
        }
        XCTAssertTrue(world.texts.isEmpty)
        await phone.pass(seconds: 6)
        await until("the assistant took the text") { self.world.texts == ["please keep this"] }
        await until("acknowledged") { await self.computerHas(self.phone.rows) }
    }

    /// The relay said OK and lost the event: the link sends the text again.
    func testEventTheRelayLostIsSentAgain() async throws {
        try await pair()
        // Nothing of the pairing's own traffic is still on its way: the
        // next publish the relay sees is the text's.
        await until("the pairing's publishes are done") { await self.phone.snapshot.waitingPublishes == 0 }
        world.act { room, _, _ in room.relay.faults.loseNext = 1 }
        try await phone.host.say("lost by the relay")
        await never("the lost event arrived") { !self.world.texts.isEmpty }
        await phone.pass(seconds: 6)
        await until("the assistant took the text") { self.world.texts == ["lost by the relay"] }
        await until("acknowledged") { await self.computerHas(self.phone.rows) }
        XCTAssertEqual(world.texts.count, 1)
    }

    // MARK: Connections

    /// The connections break and no relay can be reached: a text typed
    /// then waits (it is not "sent"), and is delivered once when a relay
    /// is back.
    func testTextTypedOfflineIsDeliveredOnceAfterTheReconnection() async throws {
        try await pair()
        world.setOffline(true)
        world.dropConnections()
        await until("the phone knows it is offline") { await self.phone.snapshot.relaysUp == 0 }
        var snapshot = await phone.snapshot
        XCTAssertFalse(snapshot.reconciled, "a session survived the loss of every connection")

        try await phone.host.say("typed offline")
        let rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.queued])
        await phone.pass(seconds: 3)
        XCTAssertTrue(world.texts.isEmpty)

        world.setOffline(false)
        await phone.pass(seconds: 3)
        await until("reconnected") { await self.phone.snapshot.relaysUp == 1 }
        await phone.pass(seconds: 6)
        await until("the assistant took the text") { self.world.texts == ["typed offline"] }
        await until("acknowledged") { await self.computerHas(self.phone.rows) }
        // The answer could only be used in a session opened after the
        // reconnection (by the host, or by the link when the assistant
        // asked for one).
        snapshot = await phone.snapshot
        XCTAssertTrue(snapshot.reconciled)
        await phone.pass(seconds: 6)
        XCTAssertEqual(world.texts.count, 1)
    }

    /// What the assistant wrote while the phone was away arrives after the
    /// reconnection, in order.
    func testMessagesWrittenWhileThePhoneWasAwayArriveInOrder() async throws {
        try await pair()
        world.setOffline(true)
        world.dropConnections()
        await until("offline") { await self.phone.snapshot.relaysUp == 0 }
        try world.act { _, assistant, now in
            try assistant.post("first", now: now)
            try assistant.post("second", now: now)
            try assistant.post("third", now: now)
        }
        world.setOffline(false)
        await phone.pass(seconds: 3)
        await phone.pass(seconds: 6)
        await until("all three are in the chat") { await self.incoming(self.phone.rows).count == 3 }
        let rows = await phone.rows
        XCTAssertEqual(incoming(rows).map(\.text), ["first", "second", "third"])
        await until("acknowledged") { self.world.device?.acknowledged == 3 }
    }

    /// The relay delivers everything twice, and what it stored in reverse
    /// order; later it replays everything it ever had. Every message is in
    /// the chat once, in the order it was written.
    func testDuplicatedReorderedAndReplayedDeliveriesShowEveryMessageOnce() async throws {
        try await pair()
        world.setOffline(true)
        world.dropConnections()
        await until("offline") { await self.phone.snapshot.relaysUp == 0 }
        let snapshot = await phone.snapshot
        let device = try XCTUnwrap(snapshot.device)
        func keptForThePhone() -> [String] {
            world.act { room, _, _ in room.relay.storedEvents.filter { $0.tagValues("p").contains(device) }.map(\.id) }
        }
        world.act { room, _, _ in
            room.relay.faults.duplicate = true
            room.relay.faults.reverse = true
            room.relay.faults.keepDeleted = true
        }
        let already = Set(keptForThePhone())
        try world.act { _, assistant, now in
            for text in ["m1", "m2", "m3", "m4"] { try assistant.post(text, now: now) }
        }
        // The stored wraps of the four numbered entries, in the order they
        // were written.
        let entries = keptForThePhone().filter { !already.contains($0) }
        XCTAssertEqual(entries.count, 4, "the test's four entries are not at the relay")
        world.setOffline(false)
        await phone.pass(seconds: 3)
        await phone.pass(seconds: 6)
        await until("all four are in the chat") { await self.incoming(self.phone.rows).count == 4 }
        var rows = await phone.rows
        XCTAssertEqual(incoming(rows).map(\.text), ["m1", "m2", "m3", "m4"])
        // The test's own premise, on the entries themselves: the relay
        // handed the phone each of the four numbered entries twice, and
        // newest first.
        var handed = world.eventsHandedOver
        for id in entries {
            XCTAssertGreaterThanOrEqual(handed.filter { $0 == id }.count, 2, "the relay did not deliver a numbered entry twice")
        }
        let firsts = entries.map { handed.firstIndex(of: $0) ?? -1 }
        XCTAssertFalse(firsts.contains(-1))
        XCTAssertEqual(firsts, firsts.sorted(by: >), "the relay did not serve the numbered entries newest first")

        world.act { _, assistant, _ in assistant.echo = true }
        try await phone.host.say("still there?")
        await until("answered") { await self.incoming(self.phone.rows).map(\.text).last == "Echo: still there?" }
        // A relay's replay of everything it ever stored changes nothing.
        world.act { room, _, _ in room.replayEverything() }
        await phone.pass(seconds: 1)
        await never("a replayed message was added") { await self.phone.rows.count != 6 }
        rows = await phone.rows
        XCTAssertEqual(rows.map(\.text), ["m1", "m2", "m3", "m4", "still there?", "Echo: still there?"])
        XCTAssertEqual(world.texts, ["still there?"], "the assistant took a text more than once")
        // And the replay did bring every one of the four entries again.
        let before = handed
        handed = world.eventsHandedOver
        for id in entries {
            XCTAssertGreaterThan(
                handed.filter { $0 == id }.count, before.filter { $0 == id }.count, "the relay's replay did not bring a numbered entry again")
        }
    }

    // MARK: Restarts

    /// The app ends with a text that was never delivered and starts again:
    /// the chat is as it was, and the text is delivered once.
    func testRestartWithUnsentText() async throws {
        try await pair()
        world.act { _, assistant, _ in assistant.echo = true }
        try await phone.host.say("before")
        await until("answered") { await self.incoming(self.phone.rows).map(\.text) == ["Echo: before"] }

        world.setOffline(true)
        world.dropConnections()
        await until("offline") { await self.phone.snapshot.relaysUp == 0 }
        try await phone.host.say("never left")
        let key = phone.keys.current?.publicKey.hex

        await phone.restart()
        var rows = await phone.rows
        XCTAssertEqual(rows.map(\.text), ["before", "Echo: before", "never left"], "the chat did not survive the restart")
        XCTAssertEqual(outgoing(rows).map(\.state), [.accepted, .queued])
        let snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .paired)
        XCTAssertEqual(snapshot.device, key, "the restart changed the device key")
        XCTAssertEqual(snapshot.unanswered, 1)

        world.setOffline(false)
        await phone.pass(seconds: 3)
        await phone.pass(seconds: 6)
        await until("the assistant took the text") { self.world.texts == ["before", "never left"] }
        await until("answered") { await self.incoming(self.phone.rows).map(\.text) == ["Echo: before", "Echo: never left"] }
        rows = await phone.rows
        XCTAssertTrue(computerHas(rows))
        XCTAssertEqual(rows.count, 4)
        await phone.pass(seconds: 6)
        XCTAssertEqual(world.texts.count, 2)
    }

    /// The app ended between the two saves of a text: the row is in the
    /// chat and the link never had it. The next start does not send it by
    /// itself (nothing is handed to the link except by the user): it says
    /// "not sent", and a tap sends it, once, under its own id.
    func testTextWhoseRowWasSavedAndWhoseItemWasNotIsNotSentByItself() async throws {
        try await pair()
        let itemID = "00112233aabbccdd"
        let id = try await plant("between the saves", item: itemID, state: .draft)
        await phone.restart()
        await phone.pass(seconds: 6)
        await phone.pass(seconds: 6)
        var rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.refused])
        XCTAssertEqual(outgoing(rows).map(\.code), [ChatRow.unsent])
        await never("a draft the link never had was sent by itself") { !self.world.texts.isEmpty }

        try await phone.host.retry(localID: id)
        await until("the assistant took the text") { self.world.texts == ["between the saves"] }
        XCTAssertEqual(world.textIDs, [itemID], "the text went out under another id than its row's")
        await until("acknowledged") { await self.computerHas(self.phone.rows) }
        // And once more, to see it does not go out again.
        await phone.restart()
        await phone.pass(seconds: 6)
        await phone.pass(seconds: 6)
        XCTAssertEqual(world.texts.count, 1)
        rows = await phone.rows
        XCTAssertEqual(rows.count, 1)
    }

    /// The chat cannot be read when the app starts: it is not an empty
    /// chat, there is no connection and nothing is sent meanwhile, and a
    /// draft in it is settled as soon as the chat can be read (not sent:
    /// the link never had it).
    func testDraftIsSettledWhenTheChatCanBeReadAfterTheStart() async throws {
        try await pair()
        let id = try await plant("found later", item: "8899aabbccddeeff", state: .draft)
        await phone.replaceHostWithoutStarting()
        phone.chat.setUnreadable(true)
        let before = world.everOpened
        await phone.host.start()
        await phone.pass(seconds: 6)
        let snapshot = await phone.snapshot
        XCTAssertFalse(snapshot.chatLoaded, "a chat that cannot be read was taken for an empty one")
        XCTAssertEqual(world.everOpened, before, "a relay was dialled while the chat could not be read")
        do {
            try await phone.host.say("meanwhile")
            XCTFail("a text was taken while the chat could not be read")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .notReady)
        }
        XCTAssertTrue(world.texts.isEmpty)

        phone.chat.setUnreadable(false)
        await phone.pass(seconds: 6)
        await phone.pass(seconds: 6)
        let rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.code), [ChatRow.unsent])
        await never("the draft was sent by itself") { !self.world.texts.isEmpty }
        try await phone.host.retry(localID: id)
        await until("the assistant took the text") { self.world.texts == ["found later"] }
        await until("acknowledged") { await self.computerHas(self.phone.rows) }
        await phone.pass(seconds: 6)
        XCTAssertEqual(world.texts.count, 1)
    }

    /// The link had the text and the row's change to "queued" was not
    /// saved: the next start does not send it a second time.
    func testRowWhoseQueuedStateWasNotSavedIsNotSentTwice() async throws {
        try await pair()
        world.setOffline(true)
        world.dropConnections()
        await until("offline") { await self.phone.snapshot.relaysUp == 0 }
        phone.chat.failNextStates(1)
        try await phone.host.say("once only")
        let assistant = world.act { _, assistant, _ in assistant.publicKey.hex }
        guard case .value(let disk) = phone.chat.rows(of: assistant) else { return XCTFail("the chat cannot be read") }
        XCTAssertEqual(disk.map(\.state), [.draft], "the test did not leave the row a draft on the disk")

        await phone.restart()
        let rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.queued])
        let unanswered = await phone.snapshot.unanswered
        XCTAssertEqual(unanswered, 1, "the text is in the link twice")
        world.setOffline(false)
        await phone.pass(seconds: 3)
        await phone.pass(seconds: 6)
        await until("the assistant took the text") { self.world.texts == ["once only"] }
        await phone.pass(seconds: 6)
        XCTAssertEqual(world.texts.count, 1)
    }

    /// A row says the link has its text, and the link's file does not have
    /// it. The app's own order of writes cannot produce that (the row says
    /// what became of an item before the file lets it go), so nothing is
    /// known about it: it is shown as not known, never as received, and it
    /// is not sent again by itself. A tap sends it as a new text.
    func testQueuedRowTheLinksFileDoesNotHoldIsNotKnown() async throws {
        try await pair()
        let id = try await plant("where did it go", item: "0f0e0d0c0b0a0908", state: .queued)
        await phone.restart()
        var rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.unknown], "a row whose item is gone from the link's file is not shown as not known")
        await phone.pass(seconds: 6)
        await phone.pass(seconds: 6)
        await never("a text of unknown outcome was sent by itself") { !self.world.texts.isEmpty }
        guard case .value(let disk) = phone.chat.rows(of: world.act { _, assistant, _ in assistant.publicKey.hex }) else {
            return XCTFail("the chat cannot be read")
        }
        XCTAssertEqual(disk.map(\.state), [.unknown], "\"not known\" is not on the disk")

        try await phone.host.retry(localID: id)
        await until("the assistant took the text") { self.world.texts == ["where did it go"] }
        XCTAssertNotEqual(world.textIDs, ["0f0e0d0c0b0a0908"], "a text of unknown outcome was sent again under its old id")
        await until("acknowledged") { await self.computerHas(self.phone.rows) }
        rows = await phone.rows
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].localID, id)
    }

    /// A key that cannot be read is not "no key", and a link file that
    /// cannot be read is not "not paired": nothing is dialled, and the
    /// pairing is there again when they can be read.
    func testUnreadableStorageAtTheStartConcludesNothing() async throws {
        try await pair()
        try await phone.host.say("kept")
        await until("acknowledged") { await self.computerHas(self.phone.rows) }
        for unreadableKey in [true, false] {
            if unreadableKey { phone.keys.setUnreadable(true) } else { phone.disk.setUnreadable(true) }
            let before = world.everOpened
            await phone.restart()
            var snapshot = await phone.snapshot
            XCTAssertTrue(snapshot.indeterminate)
            do {
                try await phone.host.pair(payload: try world.offer())
                XCTFail("a pairing was begun while the storage could not be read")
            } catch let refusal as PhoneHost.Refusal {
                XCTAssertEqual(refusal, .unreadable)
            }
            await phone.pass(seconds: 2)
            XCTAssertEqual(world.everOpened, before, "a relay was dialled while the storage could not be read")
            phone.keys.setUnreadable(false)
            phone.disk.setUnreadable(false)
            await phone.pass(seconds: 6)
            await reconciled()
            snapshot = await phone.snapshot
            XCTAssertEqual(snapshot.phase, .paired)
            let rows = await phone.rows
            XCTAssertEqual(rows.map(\.text), ["kept"])
        }
        XCTAssertEqual(phone.keys.saves, 1, "the device key was replaced")
    }

    // MARK: The end of a pairing

    /// "Forget this assistant" is a disconnect (`Retention`): the pairing
    /// ends, the assistant is told, and the chat stays on the phone,
    /// readable, with nothing of it in the chat of a pairing any more.
    func testForgetEndsThePairingAndTheChatStaysReadable() async throws {
        XCTAssertFalse(Retention.forgetErasesChat, "this test is of the rule \"forget keeps the chat\"")
        try await pair()
        world.act { _, assistant, _ in assistant.echo = true }
        try await phone.host.say("to be kept")
        await until("answered") { await self.incoming(self.phone.rows).count == 1 }
        let assistant = world.act { _, assistant, _ in assistant.publicKey.hex }

        let result = await phone.host.forget()
        XCTAssertEqual(result, .ended)
        let snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
        XCTAssertFalse(snapshot.mustErase, "a forget asked for the chat to be erased")
        XCTAssertNil(snapshot.scope)
        let rows = await phone.rows
        XCTAssertTrue(rows.isEmpty, "a chat without a pairing is not a live chat")
        // The chat is kept, and the assistant is one the phone knows.
        XCTAssertEqual(phone.kept.map(\.text), ["to be kept", "Echo: to be kept"])
        XCTAssertEqual(phone.shelf?.assistant, assistant)
        XCTAssertEqual(phone.shelf?.name, "Bree")
        XCTAssertEqual(phone.shelf?.connected, false)
        XCTAssertEqual(snapshot.known.map(\.assistant), [assistant])
        XCTAssertEqual(snapshot.known.map(\.name), ["Bree"])
        guard case .value(let disk) = phone.chat.rows(of: assistant) else { return XCTFail("the chat cannot be read") }
        XCTAssertEqual(disk.count, 2, "the chat is not on the disk any more")
        await until("the assistant was told") { self.world.act { _, assistant, _ in assistant.unpaired.count } == 1 }
        // The connections close once the farewell has left.
        await phone.pass(seconds: 2)
        await until("the connections are closed") { self.world.connections == 0 }
        // Also after a restart: no pairing, the chat is there.
        await phone.restart()
        XCTAssertEqual(phone.kept.map(\.text), ["to be kept", "Echo: to be kept"])
        XCTAssertEqual(world.connections, 0)
    }

    /// "Remove and erase" on the computer, and the chat could not be
    /// erased: the duty stays, the chat is not shown meanwhile, and the
    /// host erases it later by itself, with no pairing and no relay.
    func testEraseThatFailedIsDoneLater() async throws {
        try await pair()
        try world.act { _, assistant, now in try assistant.post("to erase", now: now) }
        await until("shown") { await self.incoming(self.phone.rows).count == 1 }
        let assistant = world.act { _, assistant, _ in assistant.publicKey.hex }
        let device = try XCTUnwrap(world.device?.key)
        phone.chat.failNextErases(1)
        try world.act { _, assistant, now in try assistant.unpair(device, erase: true, now: now) }
        await until("the phone knows it was removed") { await self.phone.snapshot.phase == .unpaired }
        var snapshot = await phone.snapshot
        XCTAssertTrue(snapshot.mustErase)
        guard case .value(let kept) = phone.chat.rows(of: assistant) else { return XCTFail("the chat cannot be read") }
        XCTAssertEqual(kept.count, 1)
        // A chat whose erase is owed is not shown as a chat the phone keeps.
        XCTAssertTrue(phone.kept.isEmpty, "a chat that is to be erased is shown")
        XCTAssertTrue(snapshot.known.isEmpty)
        // Even across a restart.
        phone.chat.failNextErases(1)
        await phone.restart()
        snapshot = await phone.snapshot
        XCTAssertTrue(snapshot.mustErase)
        XCTAssertTrue(phone.kept.isEmpty, "a chat that is to be erased is shown after a restart")
        await phone.pass(seconds: 6)
        snapshot = await phone.snapshot
        XCTAssertFalse(snapshot.mustErase)
        guard case .value(let disk) = phone.chat.rows(of: assistant) else { return XCTFail("the chat cannot be read") }
        XCTAssertTrue(disk.isEmpty)
    }

    /// A new pairing has a new key, and its chat begins at number 1. With
    /// the assistant the phone has a chat of (the same identity), that
    /// chat stays above, as it was, and the new one goes on below it.
    func testNewPairingWithTheSameAssistantGoesOnBelowTheChatItKept() async throws {
        try await pair()
        try world.act { _, assistant, now in try assistant.post("old chat", now: now) }
        await until("shown") { await self.incoming(self.phone.rows).count == 1 }
        let assistant = world.act { _, assistant, _ in assistant.publicKey.hex }
        let first = phone.keys.current?.publicKey.hex
        _ = await phone.host.forget()
        await until("the assistant was told") { self.world.act { _, assistant, _ in assistant.unpaired.count } == 1 }

        try await phone.host.pair(payload: try world.offer())
        await until("paired again") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        XCTAssertNotEqual(phone.keys.current?.publicKey.hex, first, "the new pairing uses the old key")
        var rows = await phone.rows
        XCTAssertTrue(rows.isEmpty, "the old chat is in the new pairing's chat")
        XCTAssertEqual(phone.kept.map(\.text), ["old chat"], "the chat the phone kept is not shown above the new pairing")
        XCTAssertEqual(phone.shelf?.connected, true)
        try world.act { _, assistant, now in try assistant.post("new chat", now: now) }
        await until("shown") { await self.incoming(self.phone.rows).count == 1 }
        rows = await phone.rows
        XCTAssertEqual(rows.map(\.text), ["new chat"])
        XCTAssertEqual(rows.map(\.number), [1])
        // What is kept is read again: a row of this pairing is not among it.
        await phone.host.view(assistant: nil)
        XCTAssertEqual(phone.kept.map(\.text), ["old chat"], "a row of this pairing is shown among the kept ones")
        // Both entries carry the number 1, each in its own pairing.
        guard case .value(let disk) = phone.chat.rows(of: assistant) else { return XCTFail("the chat cannot be read") }
        XCTAssertEqual(disk.map(\.text), ["old chat", "new chat"])
        XCTAssertEqual(disk.map(\.number), [1, 1])
        XCTAssertEqual(Set(disk.map(\.scope.device)).count, 2)
    }

    /// The phone was removed on the computer ("Remove"): the pairing ends
    /// and the chat stays readable. Paired again with that assistant, it
    /// is above the new chat.
    func testPhoneRemovedOnTheComputerKeepsItsChatReadable() async throws {
        try await pair()
        try world.act { _, assistant, now in try assistant.post("old chat", now: now) }
        await until("shown") { await self.incoming(self.phone.rows).count == 1 }
        let assistant = world.act { _, assistant, _ in assistant.publicKey.hex }
        let device = try XCTUnwrap(world.device?.key)
        try world.act { _, assistant, now in try assistant.unpair(device, now: now) }
        await until("the phone knows it was removed") { await self.phone.snapshot.phase == .unpaired }
        var rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)
        var snapshot = await phone.snapshot
        XCTAssertFalse(snapshot.mustErase, "a plain removal asked for the chat to be erased")
        XCTAssertEqual(phone.kept.map(\.text), ["old chat"], "the removed phone does not show its chat any more")
        XCTAssertEqual(phone.shelf?.connected, false)
        XCTAssertEqual(snapshot.known.map(\.assistant), [assistant])
        // Nothing can be written into it.
        do {
            try await phone.host.say("into a chat without a pairing")
            XCTFail("a text was taken with no pairing")
        } catch {}

        try await phone.host.pair(payload: try world.offer())
        await until("paired again") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(phone.kept.map(\.text), ["old chat"])
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.assistant, assistant)
    }

    /// The assistant's data was deleted on the computer: the phone erases
    /// its chat before it shows or sends anything more.
    func testWipeOnTheComputerErasesTheChat() async throws {
        try await pair()
        world.act { _, assistant, _ in assistant.echo = true }
        try await phone.host.say("before the wipe")
        await until("answered") { await self.incoming(self.phone.rows).count == 1 }
        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        await phone.pass(seconds: 6)
        await until("the chat is erased") { await self.phone.rows.isEmpty }
        await phone.pass(seconds: 6)
        await reconciled()
        try await phone.host.say("after the wipe")
        await until("answered") { await self.incoming(self.phone.rows).map(\.text) == ["Echo: after the wipe"] }
        let rows = await phone.rows
        XCTAssertEqual(rows.map(\.text), ["after the wipe", "Echo: after the wipe"])
    }
}
