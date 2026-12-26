import BrigliaLink
import SQLite3
import XCTest

/// What the phone keeps of a chat, and for how long (the owner's rule,
/// `Retention` in `ChatStore.swift`), against the assistant's end of
/// BrigliaLink through a relay in memory:
///
/// - a pairing never erases anything; the same assistant identity keeps
///   its chat above the new pairing's, another identity starts empty and
///   the chats are never mixed;
/// - a removal on the computer and "forget" leave the chat readable;
///   "remove and erase" erases every chat of that assistant, and no other;
/// - the user can delete a chat on the phone, with or without a pairing;
/// - a text that was not sent when a pairing ended is never sent by itself
///   into a later pairing: only by the user's tap, and then as a new text.
final class RetentionTests: XCTestCase {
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

    private func offline() async {
        world.setOffline(true)
        world.dropConnections()
        await until("offline") { await self.phone.snapshot.relaysUp == 0 }
    }

    private func outgoing(_ rows: [ChatRow]) -> [ChatRow] { rows.filter { $0.direction == .outgoing } }
    private func incoming(_ rows: [ChatRow]) -> [ChatRow] { rows.filter { $0.direction == .incoming } }
    private var bree: String { world.act { _, assistant, _ in assistant.publicKey.hex } }

    private func done(_ front: ChatFront) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            front.onHost { _ in continuation.resume() }
        }
    }

    private func stored(_ assistant: String) -> [ChatRow] {
        guard case .value(let rows) = phone.chat.rows(of: assistant) else {
            XCTFail("the chat cannot be read")
            return []
        }
        return rows
    }

    /// A phone whose pairing ended (by "forget", with no relay reachable)
    /// while a text was still in the link's file, and that is paired again
    /// with the same assistant afterwards.
    private func pairedAgainWithATextThatWasOnItsWay(_ text: String) async throws {
        try await pair()
        await offline()
        try await phone.host.say(text)
        let rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.queued])
        let result = await phone.host.forget()
        XCTAssertEqual(result, .ended)
        // The connections of the ended pairing close (its farewell cannot
        // leave: no relay is reachable).
        await phone.pass(seconds: 11)
        world.setOffline(false)
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
    }

    // MARK: Identities

    /// Another assistant identity starts an empty chat, and the first
    /// one's chat is not in it; the first one's chat can be looked at
    /// meanwhile, and going back to it (a new pairing with that identity)
    /// shows it again, above the new chat.
    func testAnotherAssistantStartsEmptyAndGoingBackShowsTheFirstOnesChat() async throws {
        try await pair()
        world.act { _, assistant, _ in assistant.echo = true }
        try await phone.host.say("to Bree")
        await until("answered") { await self.incoming(self.phone.rows).count == 1 }
        let bree = self.bree
        _ = await phone.host.forget()
        await until("Bree was told") { self.world.act { _, assistant, _ in assistant.unpaired.count } == 1 }

        // Another computer: another identity.
        let other = world.addAssistant(name: "Health")
        let health = world.act(on: other) { assistant, _ in assistant.publicKey.hex }
        try await phone.host.pair(payload: try world.act(on: other) { assistant, now in try assistant.offer(now: now) })
        await pairedAndReconciled()
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.assistant, health)
        var rows = await phone.rows
        XCTAssertTrue(rows.isEmpty, "a new assistant's chat does not begin empty")
        XCTAssertEqual(phone.shelf?.assistant, health)
        XCTAssertTrue(phone.kept.isEmpty, "the chat of another assistant is shown with this one")
        XCTAssertEqual(snapshot.known.map(\.assistant), [bree], "the first assistant's chat is not kept")
        try world.act(on: other) { assistant, now in try assistant.post("from Health", now: now) }
        await until("shown") { await self.phone.rows.map(\.text) == ["from Health"] }

        // The first one's chat, looked at while paired with the second.
        await phone.host.view(assistant: bree)
        XCTAssertEqual(phone.shelf?.assistant, bree)
        XCTAssertEqual(phone.shelf?.connected, false)
        XCTAssertEqual(phone.kept.map(\.text), ["to Bree", "Echo: to Bree"])
        rows = await phone.rows
        XCTAssertEqual(rows.map(\.text), ["from Health"], "looking at another chat changed the chat of the pairing")
        await phone.host.view(assistant: nil)
        XCTAssertEqual(phone.shelf?.assistant, health)
        XCTAssertTrue(phone.kept.isEmpty)

        // Back to the first one: its chat is there again, and only its.
        _ = await phone.host.forget()
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.assistant, bree)
        rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(phone.kept.map(\.text), ["to Bree", "Echo: to Bree"])
        XCTAssertEqual(phone.shelf?.connected, true)
        XCTAssertEqual(Set(snapshot.known.map(\.assistant)), [bree, health])
        await phone.host.view(assistant: health)
        XCTAssertEqual(phone.kept.map(\.text), ["from Health"])
        XCTAssertEqual(stored(bree).map(\.text), ["to Bree", "Echo: to Bree"])
        XCTAssertEqual(stored(health).map(\.text), ["from Health"])
    }

    /// "Remove and erase" on the computer erases every chat of that
    /// assistant on the phone (whatever pairing its rows are of), and the
    /// chat of no other assistant.
    func testRemoveAndEraseErasesEveryChatOfThatAssistantAndNoOther() async throws {
        try await pair()
        try world.act { _, assistant, now in try assistant.post("of the first pairing", now: now) }
        await until("shown") { await self.incoming(self.phone.rows).count == 1 }
        let bree = self.bree
        var device = try XCTUnwrap(world.device?.key)
        try world.act { _, assistant, now in try assistant.unpair(device, now: now) }
        await until("removed") { await self.phone.snapshot.phase == .unpaired }
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        try world.act { _, assistant, now in try assistant.post("of the second pairing", now: now) }
        await until("shown") { await self.incoming(self.phone.rows).count == 1 }
        XCTAssertEqual(stored(bree).map(\.text), ["of the first pairing", "of the second pairing"])

        // A chat the phone keeps of another assistant.
        let other = String(repeating: "c", count: 64)
        let elsewhere = ChatScope(assistant: other, device: String(repeating: "d", count: 64), wipe: 0)
        try phone.chat.add(ChatRow(
            localID: UUID().uuidString, scope: elsewhere, direction: .incoming, number: 1, itemID: "x", role: "assistant", kind: .text,
            text: "another assistant's chat", sentAt: 1, state: .shown, code: nil))
        try phone.chat.endPairing(elsewhere, name: "Other", held: [], at: 1)

        device = try XCTUnwrap(world.act { _, assistant, _ in assistant.devices.last?.key })
        // The erase fails at first. From the moment it is owed, the chat
        // is not shown as one the phone keeps, although the phone has
        // an entry for it (from the first pairing's end) and its rows.
        phone.chat.failNextErases(1)
        try world.act { _, assistant, now in try assistant.unpair(device, erase: true, now: now) }
        await until("removed, the erase is owed") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .unpaired && snapshot.mustErase
        }
        XCTAssertFalse(stored(bree).isEmpty, "the test's erase did not fail")
        let owing = await phone.snapshot
        XCTAssertEqual(owing.known.map(\.assistant), [other], "a chat whose erase is owed is listed as a chat the phone keeps")
        XCTAssertNotEqual(phone.shelf?.assistant, bree, "a chat whose erase is owed is shown")
        await phone.pass(seconds: 6)
        await until("removed and erased") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .unpaired && !snapshot.mustErase
        }
        XCTAssertTrue(stored(bree).isEmpty, "a row of that assistant is left after \"remove and erase\"")
        XCTAssertEqual(stored(other).map(\.text), ["another assistant's chat"])
        let snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.known.map(\.assistant), [other])
        XCTAssertEqual(phone.shelf?.assistant, other)
        XCTAssertEqual(phone.kept.map(\.text), ["another assistant's chat"])
    }

    // MARK: A text that was not sent when the pairing ended

    /// It was in the link's file when the pairing ended: it may have
    /// reached the computer, so its row says "not known" from then on. It
    /// is never sent by itself into the later pairing. The user's tap
    /// sends it as a new text of the chat of that moment, once; the old
    /// row says it was sent again and cannot be tapped twice.
    func testTextThatWasOnItsWayIsSentOnlyByATapAndThenAsANewText() async throws {
        try await pairedAgainWithATextThatWasOnItsWay("typed while offline")
        await phone.pass(seconds: 12)
        await never("a text of an ended pairing was sent by itself") { !self.world.texts.isEmpty }
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.unanswered, 0, "the new link holds an item of the old pairing")
        var rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(phone.kept.map(\.text), ["typed while offline"])
        XCTAssertEqual(phone.kept.map(\.state), [.unknown], "a text that was in the link's file says more than is known")

        let old = try XCTUnwrap(phone.kept.first)
        try await phone.host.carry(localID: old.localID, scope: snapshot.scope)
        await until("the assistant took it") { self.world.texts == ["typed while offline"] }
        rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.text), ["typed while offline"])
        let new = try XCTUnwrap(outgoing(rows).first)
        XCTAssertNotEqual(new.localID, old.localID)
        XCTAssertNotEqual(new.itemID, old.itemID, "a text sent again is a resend of the old item")
        XCTAssertEqual(new.scope, snapshot.scope)
        XCTAssertEqual(phone.kept.map(\.state), [.resent])
        XCTAssertEqual(phone.kept.map(\.code), [new.localID])
        XCTAssertEqual(phone.kept.map(\.text), ["typed while offline"], "the old row does not say what was typed any more")

        // A second tap does nothing; neither does a tap on a text of the
        // chat of this pairing, or on one that was answered.
        do {
            try await phone.host.carry(localID: old.localID, scope: snapshot.scope)
            XCTFail("a text that was sent again was sent again")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .notReady)
        }
        do {
            try await phone.host.carry(localID: new.localID, scope: snapshot.scope)
            XCTFail("a text of this pairing was carried")
        } catch {}
        await phone.pass(seconds: 12)
        XCTAssertEqual(world.texts, ["typed while offline"], "the text went twice")
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.unanswered, 0)
    }

    /// A text the phone keeps of one assistant is never sent to another:
    /// not by a tap while the phone is paired with the other one and the
    /// first one's chat is being looked at.
    func testKeptTextOfOneAssistantIsNotSentToAnother() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        await offline()
        try await phone.host.say("for Bree only")
        _ = await phone.host.forget()
        await phone.pass(seconds: 11)
        world.setOffline(false)
        let other = world.addAssistant(name: "Health")
        try await phone.host.pair(payload: try world.act(on: other) { assistant, now in try assistant.offer(now: now) })
        await pairedAndReconciled()
        await phone.host.view(assistant: bree)
        let kept = try XCTUnwrap(phone.kept.first)
        XCTAssertEqual(kept.text, "for Bree only")
        let snapshot = await phone.snapshot
        do {
            try await phone.host.carry(localID: kept.localID, scope: snapshot.scope)
            XCTFail("a text of another assistant's chat was taken")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .notReady)
        }
        // The interface's side does not even ask.
        hop.run()
        XCTAssertEqual(front.shelf?.rows.map(\.text), ["for Bree only"])
        XCTAssertFalse(front.canSendAgain)
        front.retry(try XCTUnwrap(UUID(uuidString: kept.localID)))
        await done(front)
        await phone.pass(seconds: 12)
        XCTAssertTrue(world.act(on: other) { assistant, _ in assistant.texts }.isEmpty, "a text for one assistant reached another")
        XCTAssertTrue(world.texts.isEmpty)
        let rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(phone.kept.map(\.state), [.unknown])
    }

    /// It never was in the link's file (the link could not save it): it
    /// never left the phone, and its row keeps saying so ("not sent")
    /// after the pairing ended. The same rule: only a tap, a new text.
    func testTextThatNeverLeftSaysNotSentAfterThePairingEnded() async throws {
        try await pair()
        phone.disk.failNextSaves(1)
        try await phone.host.say("never left")
        var rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.code), [ChatRow.unsent], "the test's write of the link's file did not fail")
        // And a draft whose row never heard of the link at all.
        let current = await phone.snapshot
        let scope = try XCTUnwrap(current.scope)
        try phone.chat.add(ChatRow(
            localID: UUID().uuidString, scope: scope, direction: .outgoing, number: nil, itemID: "0102030405060708", role: "user",
            kind: .text, text: "a draft", sentAt: 1, state: .draft, code: nil))
        _ = await phone.host.forget()
        XCTAssertEqual(phone.kept.map(\.state), [.refused, .refused])
        XCTAssertEqual(phone.kept.map(\.code), [ChatRow.unsent, ChatRow.unsent])

        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        await phone.pass(seconds: 12)
        await never("a text of an ended pairing was sent by itself") { !self.world.texts.isEmpty }
        let snapshot = await phone.snapshot
        try await phone.host.carry(localID: try XCTUnwrap(phone.kept.first).localID, scope: snapshot.scope)
        await until("the assistant took it") { self.world.texts == ["never left"] }
        rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.text), ["never left"])
        XCTAssertEqual(phone.kept.map(\.state), [.resent, .refused])
    }

    /// The step that sends a kept text again could not be written, or was
    /// written and reported a failure: either way nothing is handed to the
    /// link behind the user's back, and the text cannot go twice.
    func testSendingAKeptTextAgainThatCouldNotBeWritten() async throws {
        try await pairedAgainWithATextThatWasOnItsWay("typed while offline")
        let snapshot = await phone.snapshot
        let old = try XCTUnwrap(phone.kept.first)

        // Not written: nothing changed.
        phone.chat.failNextCarries(1)
        do {
            try await phone.host.carry(localID: old.localID, scope: snapshot.scope)
            XCTFail("a failed write was reported as done")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .storage)
        }
        var rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(phone.kept.map(\.state), [.unknown])

        // Written, and reported as failed: the old row says "sent again",
        // the new one is a draft the link never had. It is shown as not
        // sent, and is not sent by itself.
        phone.chat.failNextCarries(1, afterWriting: true)
        do {
            try await phone.host.carry(localID: old.localID, scope: snapshot.scope)
            XCTFail("a failed write was reported as done")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .storage)
        }
        rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.text), ["typed while offline"])
        XCTAssertEqual(outgoing(rows).map(\.code), [ChatRow.unsent])
        XCTAssertEqual(phone.kept.map(\.state), [.resent])
        await phone.pass(seconds: 12)
        await never("a text was sent behind the user's back") { !self.world.texts.isEmpty }
        let unanswered = await phone.snapshot.unanswered
        XCTAssertEqual(unanswered, 0)
        // The user's tap on the new row sends it, once.
        try await phone.host.retry(localID: try XCTUnwrap(outgoing(rows).first).localID, scope: snapshot.scope)
        await until("the assistant took it") { self.world.texts == ["typed while offline"] }
        await phone.pass(seconds: 12)
        XCTAssertEqual(world.texts.count, 1)
    }

    // MARK: The end of a pairing that cannot be written down

    /// "Forget" while the chat cannot be written: the rows could not say
    /// what became of their texts, so the pairing stands, nothing was
    /// changed, and asking again works.
    func testForgetIsRefusedWhileTheChatCannotBeWritten() async throws {
        try await pair()
        world.act { _, assistant, _ in assistant.echo = true }
        try await phone.host.say("before")
        await until("answered") { await self.incoming(self.phone.rows).count == 1 }
        phone.chat.failNextEndings(1)
        let refused = await phone.host.forget()
        XCTAssertEqual(refused, .unchanged)
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .paired, "the pairing ended although its chat could not be settled")
        XCTAssertTrue(snapshot.known.isEmpty)
        XCTAssertEqual(snapshot.custodyRefusals, 1)
        XCTAssertEqual(world.act { _, assistant, _ in assistant.unpaired.count }, 0, "the assistant was told of a forget that did not happen")
        // The chat is read again and goes on.
        await pairedAndReconciled()
        try await phone.host.say("still here")
        await until("answered") { await self.incoming(self.phone.rows).count == 2 }

        let ended = await phone.host.forget()
        XCTAssertEqual(ended, .ended)
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
        XCTAssertEqual(phone.kept.count, 4)
    }

    /// A removal on the computer arrives while the chat cannot be
    /// written: the phone does not end the pairing then (it would lose
    /// what became of its texts). The computer tells a removed phone
    /// again when it hears it, and then the pairing ends, the chat kept.
    func testRemovalThatCouldNotBeWrittenDownIsTakenWhenItIsToldAgain() async throws {
        try await pair()
        try world.act { _, assistant, now in try assistant.post("old chat", now: now) }
        await until("shown") { await self.incoming(self.phone.rows).count == 1 }
        let device = try XCTUnwrap(world.device?.key)
        phone.chat.failNextEndings(1)
        try world.act { _, assistant, now in try assistant.unpair(device, now: now) }
        await until("the farewell was refused") { await self.phone.snapshot.custodyRefusals == 1 }
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .paired)
        XCTAssertTrue(snapshot.known.isEmpty)

        // The phone is heard again (a new session's hello), half a minute
        // later: the computer says it once more.
        await phone.host.background()
        await phone.pass(seconds: 31)
        await phone.host.foreground()
        await until("the phone knows it was removed") {
            await self.phone.pass(seconds: 1)
            return await self.phone.snapshot.phase == .unpaired
        }
        snapshot = await phone.snapshot
        XCTAssertFalse(snapshot.mustErase)
        XCTAssertEqual(phone.kept.map(\.text), ["old chat"])
    }

    // MARK: The user deletes a chat

    /// "Delete this chat" for a chat the phone keeps of an assistant it
    /// is no longer paired with. It is owed from the moment it was asked:
    /// an erase that fails is done later, also by another run of the app,
    /// and the chat is not shown meanwhile. Nothing of it is left in the
    /// chat's files.
    func testDeletingAKeptChatIsOwedUntilItIsDoneAndLeavesNothing() async throws {
        phone = TestPhone(world: world, realFiles: true)
        try await pair()
        world.act { _, assistant, _ in assistant.echo = true }
        try await phone.host.say("secret words")
        await until("answered") { await self.incoming(self.phone.rows).count == 1 }
        let bree = self.bree
        _ = await phone.host.forget()
        XCTAssertEqual(phone.kept.count, 2)

        // It cannot even be recorded: refused, nothing changed.
        phone.chat.failNextOwes(1)
        do {
            try await phone.host.deleteChat(assistant: bree)
            XCTFail("a deletion that could not be recorded was taken")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .storage)
        }
        XCTAssertEqual(phone.kept.count, 2)

        phone.chat.failNextErases(1)
        try await phone.host.deleteChat(assistant: bree)
        guard case .value(let owed) = phone.chat.owed() else { return XCTFail("the duties cannot be read") }
        XCTAssertEqual(owed, [bree], "a deletion that failed is not owed")
        XCTAssertEqual(stored(bree).count, 2, "the test's erase did not fail")
        XCTAssertTrue(phone.kept.isEmpty, "a chat the user deleted is still shown")
        var snapshot = await phone.snapshot
        XCTAssertTrue(snapshot.known.isEmpty)

        // The app ends before it could try again: the next run does it.
        await phone.restart()
        guard case .value(let after) = phone.chat.owed() else { return XCTFail("the duties cannot be read") }
        XCTAssertTrue(after.isEmpty)
        XCTAssertTrue(stored(bree).isEmpty, "the chat is still stored")
        snapshot = await phone.snapshot
        XCTAssertTrue(snapshot.known.isEmpty)
        XCTAssertNil(phone.shelf)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: phone.directory.path)) ?? []
        XCTAssertFalse(names.isEmpty)
        for name in names {
            let data = (try? Data(contentsOf: phone.directory.appendingPathComponent(name))) ?? Data()
            XCTAssertNil(data.range(of: Data("secret words".utf8)), "\(name) still holds the text")
        }
    }

    /// The same while paired with that assistant: every row of it goes
    /// (the pairing's and the earlier ones'), the pairing stands, and the
    /// chat goes on, empty.
    func testDeletingTheChatOfThePairingLeavesThePairingAndAnEmptyChat() async throws {
        try await pair()
        world.act { _, assistant, _ in assistant.echo = true }
        try await phone.host.say("of the first pairing")
        await until("answered") { await self.incoming(self.phone.rows).count == 1 }
        let bree = self.bree
        _ = await phone.host.forget()
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        try await phone.host.say("of the second pairing")
        await until("answered") { await self.incoming(self.phone.rows).count == 1 }
        XCTAssertEqual(phone.kept.count, 2)

        try await phone.host.deleteChat(assistant: bree)
        var rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)
        XCTAssertTrue(phone.kept.isEmpty)
        XCTAssertTrue(stored(bree).isEmpty)
        let snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .paired, "deleting the chat ended the pairing")
        await pairedAndReconciled()
        try await phone.host.say("after the deletion")
        await until("answered") { await self.incoming(self.phone.rows).map(\.text) == ["Echo: after the deletion"] }
        rows = await phone.rows
        XCTAssertEqual(rows.map(\.text), ["after the deletion", "Echo: after the deletion"])
    }

    // MARK: The interface's side

    /// What the phone keeps is shown read-only: its marks say what is
    /// known (nothing of it is "sending"), a tap on a text that was not
    /// answered does nothing while the phone is not paired with that
    /// assistant, and sends it as a new text when it is.
    func testWhatThePhoneKeepsIsReadOnlyAndATapSendsAgainOnlyWhenPairedWithThatAssistant() async throws {
        let hop = ManualHop()
        var front = phone.front(hop)
        try await pair()
        await offline()
        try await phone.host.say("typed while offline")
        _ = await phone.host.forget()
        hop.run()
        XCTAssertNil(front.scope)
        XCTAssertTrue(front.rows.isEmpty)
        let shelf = try XCTUnwrap(front.shelf)
        XCTAssertEqual(shelf.rows.map(\.text), ["typed while offline"])
        XCTAssertEqual(front.known.map(\.assistant), [shelf.assistant])
        XCTAssertEqual(shelf.rows.map { front.archivedMark(of: $0) }, [.unknown])
        XCTAssertFalse(front.canSendAgain)
        // No chat to type into.
        front.compose("into a chat without a pairing")
        XCTAssertEqual(front.draft, "")
        XCTAssertNil(front.send("into a chat without a pairing"))
        // A tap does nothing.
        let id = try XCTUnwrap(UUID(uuidString: shelf.rows[0].localID))
        front.retry(id)
        await done(front)
        hop.run()
        XCTAssertEqual(front.shelf?.rows.map(\.state), [.unknown])

        await phone.pass(seconds: 11)
        world.setOffline(false)
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        hop.run()
        XCTAssertTrue(front.canSendAgain)
        XCTAssertEqual(front.shelf?.connected, true)
        front.retry(id)
        await done(front)
        await until("the assistant took it") { self.world.texts == ["typed while offline"] }
        hop.run()
        XCTAssertEqual(front.shelf?.rows.map { front.archivedMark(of: $0) }, [.resent])
        XCTAssertEqual(front.rows.map(\.text), ["typed while offline"])

        // A front of a later run reads a row of an ended pairing that
        // still says "on its way" (a store written before this rule) as
        // not known, never as sending.
        front = phone.front(ManualHop())
        var row = shelf.rows[0]
        for state in [ChatRow.State.draft, .queued] {
            row.state = state
            XCTAssertEqual(front.archivedMark(of: row), .unknown)
        }
    }

    /// The user deletes the chat of the pairing while the interface holds
    /// a text for it that could not be written, has a text in the
    /// composer, and an answer "it was not taken" is on its way: all of
    /// it goes with the chat, and the answer is not let in afterwards.
    func testDeletingAChatTakesWhatTheInterfaceHoldsForIt() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        hop.run()
        let bree = self.bree
        // A text that could not be written to the chat: held as not sent.
        phone.chat.failNextAdds(1)
        XCTAssertNotNil(front.send("held as not sent"))
        await done(front)
        hop.run()
        XCTAssertEqual(front.extras.map(\.text), ["held as not sent"])
        front.compose("typed and not sent")
        // Another one, whose answer is still on its way to the interface.
        phone.chat.failNextAdds(1)
        XCTAssertNotNil(front.send("its answer comes late"))
        await done(front)
        XCTAssertEqual(hop.count > 0, true)

        front.delete(assistant: bree)
        XCTAssertEqual(front.heldCount, 0, "a text held for a deleted chat is still in memory")
        XCTAssertNil(front.keptComposing, "what was typed in a deleted chat is still in the composer")
        await done(front)
        hop.run()
        XCTAssertEqual(front.heldCount, 0, "an answer about a text from before the deletion was let in")
        XCTAssertTrue(front.extras.isEmpty)
        XCTAssertEqual(front.draft, "")
        // The chat after the deletion works as any other.
        XCTAssertNotNil(front.send("after the deletion"))
        await done(front)
        await until("the assistant took it") { self.world.texts == ["after the deletion"] }
    }

    // MARK: The pairing code

    /// What a code is refused for, each with its own word, before anything
    /// is saved; and a code that is taken although it was pasted with
    /// blanks around it.
    func testPairingCodeIsReadStrictlyAndRefusedInPlainWords() async throws {
        await phone.host.start()
        let good = try world.offer()
        func refusal(_ payload: String) async -> PhoneHost.Refusal? {
            do {
                try await phone.host.pair(payload: payload)
                return nil
            } catch {
                return error as? PhoneHost.Refusal
            }
        }
        for garbage in ["", "hello", "https://example.com/pair?v=1", good + "&x=1", good.replacingOccurrences(of: "v=1", with: "v=2"),
                        String(good.dropLast(12))] {
            let answer = await refusal(garbage)
            XCTAssertEqual(answer, .code, "taken as a pairing code: \(garbage.prefix(40))")
        }
        XCTAssertEqual(phone.keys.saves, 0)
        XCTAssertEqual(phone.disk.saves, 0)

        // Its time is over (by the phone's clock).
        let offer = try PairingOffer(payload: good)
        let late = try PairingOffer(
            assistant: offer.assistant, relays: offer.relays, secret: offer.secret, name: offer.name,
            expiresAt: world.clock.now().seconds - 1).payload()
        let expired = await refusal(late)
        XCTAssertEqual(expired, .expired)
        XCTAssertEqual(phone.keys.saves, 0)

        // Pasted with blanks and a line end around it: taken.
        let taken = await refusal("  \n" + good + " \n")
        XCTAssertNil(taken)
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase == .pairing || snapshot.phase == .paired, true)
        XCTAssertEqual(snapshot.pairingExpires != nil || snapshot.phase == .paired, true)
        await pairedAndReconciled()
        snapshot = await phone.snapshot
        XCTAssertNil(snapshot.pairingExpires)

        // Paired: another code is refused, and the pairing stands.
        let second = await refusal(try world.offer())
        XCTAssertEqual(second, .paired)
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .paired)
        XCTAssertEqual(phone.keys.saves, 1)
    }

    /// A pairing that is being made and is given up (the computer never
    /// answered): no pairing, no chat kept of it, and the phone can be
    /// paired afterwards.
    func testPairingThatIsGivenUpLeavesNothing() async throws {
        await phone.host.start()
        // The computer is off: the request is not answered.
        world.act { _, assistant, _ in assistant.stop() }
        let code = try world.offer()
        try await phone.host.pair(payload: code)
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .pairing)
        XCTAssertEqual(snapshot.pairingExpires, try PairingOffer(payload: code).expiresAt)
        let given = await phone.host.forget()
        XCTAssertEqual(given, .ended)
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
        XCTAssertNil(snapshot.pairingExpires)
        XCTAssertTrue(snapshot.known.isEmpty, "a pairing that never was is kept as a chat")
        XCTAssertNil(phone.shelf)

        world.act { _, assistant, now in assistant.start(now: now) }
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
    }

    // MARK: The store

    /// The store's own step for a kept text that is sent again: only a
    /// text of that assistant that is archive and was not answered; once;
    /// and the new row with it, or nothing at all.
    func testStoreCarriesOnlyAKeptTextThatWasNotAnswered() throws {
        let store = SQLiteChatStore(url: phone.directory.appendingPathComponent("carry.sqlite"))
        let assistant = String(repeating: "a", count: 64)
        let old = ChatScope(assistant: assistant, device: String(repeating: "1", count: 64), wipe: 0)
        let live = ChatScope(assistant: assistant, device: String(repeating: "2", count: 64), wipe: 0)
        func row(_ id: String, _ scope: ChatScope, _ direction: ChatRow.Direction, _ state: ChatRow.State, code: String? = nil) -> ChatRow {
            ChatRow(
                localID: id, scope: scope, direction: direction, number: direction == .incoming ? Int64(id.count) : nil,
                itemID: "item-" + id, role: "user", kind: .text, text: "text " + id, sentAt: 1, state: state, code: code)
        }
        for stored in [
            row("unknown", old, .outgoing, .unknown), row("unsent", old, .outgoing, .refused, code: ChatRow.unsent),
            row("answered", old, .outgoing, .accepted), row("refused", old, .outgoing, .refused, code: "test"),
            row("incoming", old, .incoming, .shown), row("live", live, .outgoing, .unknown),
            row("elsewhere", ChatScope(assistant: String(repeating: "b", count: 64), device: old.device, wipe: 0), .outgoing, .unknown),
        ] {
            try store.add(stored)
        }
        var made = 0
        func new() -> ChatRow {
            made += 1
            return row("new-\(made)", live, .outgoing, .draft)
        }
        // Answered, refused by the assistant, the assistant's own, of the
        // chat of this moment, not there at all: none of them.
        for id in ["answered", "refused", "incoming", "live", "elsewhere", "no such row"] {
            XCTAssertThrowsError(try store.carry(localID: id, as: new()), "carried: \(id)")
        }
        guard case .value(let before) = store.rows(of: assistant) else { return XCTFail("the chat cannot be read") }
        XCTAssertEqual(before.map(\.state), [.unknown, .refused, .accepted, .refused, .shown, .unknown], "a refused carry changed a row")

        let first = new()
        try store.carry(localID: "unknown", as: first)
        XCTAssertThrowsError(try store.carry(localID: "unknown", as: new()), "a text was carried twice")
        // The new row's id is taken: nothing is changed, the old row included.
        XCTAssertThrowsError(try store.carry(localID: "unsent", as: first))
        guard case .value(let after) = store.rows(of: assistant) else { return XCTFail("the chat cannot be read") }
        XCTAssertEqual(after.count, 7)
        XCTAssertEqual(after.first { $0.localID == "unknown" }?.state, .resent)
        XCTAssertEqual(after.first { $0.localID == "unknown" }?.code, first.localID)
        XCTAssertEqual(after.first { $0.localID == "unknown" }?.text, "text unknown")
        XCTAssertEqual(after.first { $0.localID == "unsent" }?.state, .refused, "a carry that added no row marked the old one")
        XCTAssertEqual(after.last?.localID, first.localID)
        XCTAssertEqual(after.last?.state, .draft)
    }

    /// A database as the first slice of the app left it (layout 2: the
    /// rows of one pairing, a draft and a text on its way among them) is
    /// brought to this layout when it is opened: every row as it was, the
    /// assistant a chat the phone keeps, nothing owed. A host on it sends
    /// nothing: the rows are of no pairing of this moment.
    func testChatOfTheFirstSliceIsKeptAsItIsAndNothingOfItIsSent() async throws {
        let assistant = bree
        let url = phone.directory.appendingPathComponent("old.sqlite")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let device = String(repeating: "d", count: 64)
        for sql in [
            """
            CREATE TABLE rows (
                position INTEGER PRIMARY KEY AUTOINCREMENT, assistant TEXT NOT NULL, device TEXT NOT NULL, wipe INTEGER NOT NULL,
                local_id TEXT NOT NULL UNIQUE, direction TEXT NOT NULL, number INTEGER, item_id TEXT NOT NULL, role TEXT NOT NULL,
                kind TEXT NOT NULL, body TEXT NOT NULL, sent_at INTEGER NOT NULL, state TEXT NOT NULL, code TEXT)
            """,
            "CREATE UNIQUE INDEX rows_incoming ON rows (assistant, device, wipe, number) WHERE number IS NOT NULL",
            "CREATE INDEX rows_item ON rows (assistant, item_id)",
            "INSERT INTO rows (assistant, device, wipe, local_id, direction, number, item_id, role, kind, body, sent_at, state, code) VALUES "
                + "('\(assistant)', '\(device)', 0, 'A1', 'out', NULL, 'aa', 'user', 'text', 'answered', 10, 'accepted', NULL), "
                + "('\(assistant)', '\(device)', 0, 'A2', 'in', 1, 'bb', 'assistant', 'text', 'an answer', 20, 'shown', NULL), "
                + "('\(assistant)', '\(device)', 0, 'A3', 'out', NULL, 'cc', 'user', 'text', 'was on its way', 30, 'queued', NULL), "
                + "('\(assistant)', '\(device)', 0, 'A4', 'out', NULL, 'dd', 'user', 'text', 'a draft', 40, 'draft', NULL)",
            "PRAGMA user_version = 2",
        ] {
            XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK, sql)
        }
        sqlite3_close(handle)

        for _ in 0..<2 {
            let store = SQLiteChatStore(url: url)
            guard case .value(let rows) = store.rows(of: assistant), case .value(let known) = store.known(),
                  case .value(let owed) = store.owed() else { return XCTFail("the old chat cannot be read") }
            XCTAssertEqual(rows.map(\.text), ["answered", "an answer", "was on its way", "a draft"])
            XCTAssertEqual(rows.map(\.state), [.accepted, .shown, .queued, .draft], "bringing the chat to this layout changed a row")
            XCTAssertEqual(known, [KnownChat(assistant: assistant, name: "", used: 40)])
            XCTAssertTrue(owed.isEmpty)
        }

        // The app on that store, paired with that very assistant again:
        // the old rows are above, and none of them is sent.
        let directory = phone.directory
        for name in ["chat.sqlite", "chat.sqlite-wal", "chat.sqlite-shm"] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        try FileManager.default.moveItem(at: url, to: directory.appendingPathComponent("chat.sqlite"))
        try? FileManager.default.removeItem(atPath: url.path + "-wal")
        try? FileManager.default.removeItem(atPath: url.path + "-shm")
        try await pair()
        await phone.pass(seconds: 12)
        await never("a text of the old store was sent by itself") { !self.world.texts.isEmpty }
        let rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(phone.kept.map(\.text), ["answered", "an answer", "was on its way", "a draft"])
    }
}
