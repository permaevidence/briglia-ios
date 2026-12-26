import BrigliaLink
import SQLite3
import XCTest

/// The second session's review of the app's second slice (2026-11-17):
/// what it found in the rule for the chats the phone keeps, each with the
/// check that fails on the code as the builder left it (`646ba00`).
///
/// - an erase that cannot be done touches no other assistant's chat, and
///   is done later (the store removed the whole database before);
/// - a chat whose deletion the user asked for is not shown, read or written
///   into from that moment on, also while the erase cannot be done yet;
/// - a chat from before a wipe the phone did not see (it was not paired
///   then) is not shown above the new pairing's, and is erased;
/// - a "forget" or a "delete this chat" that was not done is said;
/// - what is shown as one assistant's chat is that assistant's and no
///   other's (the interface's side decides it where it is tested);
/// - a text that was on its way when its chat was deleted reaches the
///   computer (it was sent) and does not come back as a row.
final class RetentionReviewTests: XCTestCase {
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

    private func owed() -> [String] {
        guard case .value(let assistants) = phone.chat.owed() else {
            XCTFail("the deletions that are owed cannot be read")
            return []
        }
        return assistants
    }

    /// A chat the phone keeps of another assistant, written straight into
    /// the store.
    private func keepAChatOfAnotherAssistant() throws -> String {
        let other = String(repeating: "c", count: 64)
        let elsewhere = ChatScope(assistant: other, device: String(repeating: "d", count: 64), wipe: 0)
        try phone.chat.add(ChatRow(
            localID: UUID().uuidString, scope: elsewhere, direction: .incoming, number: 1, itemID: "x", role: "assistant", kind: .text,
            text: "another assistant's chat", sentAt: 1, state: .shown, code: nil))
        try phone.chat.endPairing(elsewhere, name: "Other", held: [], at: 1)
        return other
    }

    // MARK: The store: an erase is one assistant's

    private func temporaryStore() throws -> (SQLiteChatStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-review-\(UUID().uuidString)", isDirectory: true)
        try DurableFile.prepareDirectory(directory)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("chat.sqlite")
        return (SQLiteChatStore(url: url), url)
    }

    private func row(_ assistant: String, _ text: String, wipe: Int64 = 0, number: Int64) -> ChatRow {
        ChatRow(
            localID: UUID().uuidString, scope: ChatScope(assistant: assistant, device: String(repeating: "d", count: 64), wipe: wipe),
            direction: .incoming, number: number, itemID: "m\(number)", role: "assistant", kind: .text, text: text, sentAt: 1,
            state: .shown, code: nil)
    }

    private func texts(_ store: SQLiteChatStore, _ assistant: String) -> [String] {
        guard case .value(let rows) = store.rows(of: assistant) else {
            XCTFail("the chat cannot be read")
            return []
        }
        return rows.map(\.text)
    }

    /// An erase that cannot be done (here: another connection is in the
    /// middle of a write) throws, and nothing is touched: not the chat it
    /// was for, not the chat of another assistant, not a deletion the user
    /// asked for. Asked again, it is done, and only for its assistant.
    /// (Before, any failure of an erase removed the whole database.)
    func testEraseThatCannotBeDoneLeavesEveryOtherChatAndIsDoneLater() throws {
        let (store, url) = try temporaryStore()
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
        try store.add(row(a, "of the chat to erase", number: 1))
        try store.add(row(b, "another assistant's chat", number: 1))
        try store.endPairing(ChatScope(assistant: b, device: String(repeating: "d", count: 64), wipe: 0), name: "Other", held: [], at: 1)
        try store.owe(assistant: b)

        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &writer, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close_v2(writer) }
        XCTAssertEqual(sqlite3_exec(writer, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try store.erase(assistant: a), "an erase that could not be done was reported as done")
        XCTAssertEqual(sqlite3_exec(writer, "ROLLBACK", nil, nil, nil), SQLITE_OK)

        XCTAssertEqual(texts(store, b), ["another assistant's chat"], "an erase that failed took another assistant's chat")
        XCTAssertEqual(texts(store, a), ["of the chat to erase"])
        guard case .value(let known) = store.known(), case .value(let duties) = store.owed() else { return XCTFail("the store cannot be read") }
        XCTAssertEqual(known.map(\.assistant), [b], "an erase that failed took the list of kept chats")
        XCTAssertEqual(duties, [b], "an erase that failed took a deletion the user asked for")

        try store.erase(assistant: a)
        XCTAssertTrue(texts(store, a).isEmpty)
        XCTAssertEqual(texts(store, b), ["another assistant's chat"])
    }

    /// An erase is not done while the log still holds what was deleted:
    /// when the log cannot be emptied (another connection still reads it)
    /// the erase throws, and is done when it is asked again. The pragma
    /// that empties the log says "could not" in the row it answers with,
    /// not in its result code.
    func testEraseIsNotDoneWhileTheLogCannotBeEmptied() throws {
        let (store, url) = try temporaryStore()
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
        try store.add(row(a, "a text that must not stay readable", number: 1))
        try store.add(row(b, "another assistant's chat", number: 1))

        var reader: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &reader, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close_v2(reader) }
        XCTAssertEqual(sqlite3_exec(reader, "BEGIN; SELECT count(*) FROM rows", nil, nil, nil), SQLITE_OK)
        XCTAssertThrowsError(try store.erase(assistant: a), "an erase was reported as done while the log could not be emptied")
        XCTAssertEqual(sqlite3_exec(reader, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(texts(store, b), ["another assistant's chat"])

        try store.erase(assistant: a)
        XCTAssertTrue(texts(store, a).isEmpty)
        XCTAssertEqual(texts(store, b), ["another assistant's chat"])
        let log = try FileManager.default.attributesOfItem(atPath: url.path + "-wal")[.size] as? Int ?? -1
        XCTAssertEqual(log, 0, "the log was not emptied by an erase that was reported as done")
    }

    /// What is from before a wipe is erased, and nothing else: not the
    /// rows of that assistant from the wipe generation of this moment,
    /// not another assistant's, and the assistant stays one the phone
    /// knows.
    func testStoreErasesOnlyWhatIsFromBeforeTheWipe() throws {
        let (store, _) = try temporaryStore()
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
        try store.add(row(a, "before the wipe", wipe: 0, number: 1))
        try store.add(row(a, "after the wipe", wipe: 1, number: 1))
        try store.add(row(b, "another assistant's chat", wipe: 0, number: 1))
        try store.endPairing(ChatScope(assistant: a, device: String(repeating: "d", count: 64), wipe: 0), name: "Bree", held: [], at: 1)
        try store.erase(assistant: a, before: 1)
        XCTAssertEqual(texts(store, a), ["after the wipe"])
        XCTAssertEqual(texts(store, b), ["another assistant's chat"])
        guard case .value(let known) = store.known() else { return XCTFail("the store cannot be read") }
        XCTAssertEqual(known.map(\.assistant), [a])
    }

    /// Two assistant identities with one name (the computer's phone link
    /// was reset: the new identity keeps the name) are two chats: nothing
    /// is keyed by the name.
    func testTwoIdentitiesWithOneNameAreTwoChats() async throws {
        try await pair()
        try world.act { _, assistant, now in try assistant.post("of the first Bree", now: now) }
        await until("shown") { await self.incoming(self.phone.rows).count == 1 }
        let first = self.bree
        _ = await phone.host.forget()

        let other = world.addAssistant(name: "Bree")
        let second = world.act(on: other) { assistant, _ in assistant.publicKey.hex }
        XCTAssertNotEqual(first, second)
        try await phone.host.pair(payload: try world.act(on: other) { assistant, now in try assistant.offer(now: now) })
        await pairedAndReconciled()
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.assistantName, "Bree")
        XCTAssertEqual(snapshot.known.map(\.name), ["Bree"])
        XCTAssertEqual(snapshot.known.map(\.assistant), [first])
        let rows = await phone.rows
        XCTAssertTrue(rows.isEmpty, "the chat of another assistant of the same name is this one's")
        XCTAssertTrue(phone.kept.isEmpty, "the chat of another assistant of the same name is shown with this one")
        try world.act(on: other) { assistant, now in try assistant.post("of the second Bree", now: now) }
        await until("shown") { await self.phone.rows.map(\.text) == ["of the second Bree"] }
        XCTAssertEqual(stored(first).map(\.text), ["of the first Bree"])
        XCTAssertEqual(stored(second).map(\.text), ["of the second Bree"])

        // Deleting the first one's chat leaves the second one's.
        try await phone.host.deleteChat(assistant: first)
        XCTAssertTrue(stored(first).isEmpty)
        XCTAssertEqual(stored(second).map(\.text), ["of the second Bree"])
        snapshot = await phone.snapshot
        XCTAssertTrue(snapshot.known.isEmpty)
        XCTAssertEqual(snapshot.phase, .paired)
    }

    // MARK: "Remove and erase"

    /// "Remove and erase" leaves no row of that assistant in the store,
    /// and it is never held up by a chat that cannot say what became of
    /// its texts: with the duty to erase in the same save there is nothing
    /// to write down first.
    func testRemoveAndEraseLeavesNoRowAndIsNotHeldUpByAChatThatCannotBeWritten() async throws {
        try await pair()
        try world.act { _, assistant, now in try assistant.post("to be erased", now: now) }
        await until("shown") { await self.incoming(self.phone.rows).count == 1 }
        let bree = self.bree
        let other = try keepAChatOfAnotherAssistant()
        let device = try XCTUnwrap(world.device?.key)
        // The end of a pairing could not be written to the chat right now.
        let endings = phone.chat.endings
        phone.chat.failNextEndings(1)
        try world.act { _, assistant, now in try assistant.unpair(device, erase: true, now: now) }
        await until("removed and erased") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .unpaired && !snapshot.mustErase
        }
        XCTAssertTrue(stored(bree).isEmpty, "a row of that assistant is left after \"remove and erase\"")
        XCTAssertEqual(stored(other).map(\.text), ["another assistant's chat"])
        XCTAssertEqual(phone.chat.endings, endings, "a pairing that ends with its erase asked the chat to keep it")
        let snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.custodyRefusals, 0)
        XCTAssertEqual(snapshot.known.map(\.assistant), [other])
    }

    // MARK: A deletion that is owed

    /// From the moment the user asked for it, the chat is not shown, not
    /// read and not written into, also while its erase cannot be done yet
    /// (and in another run of the app): a text is refused, and what the
    /// assistant says meanwhile is not stored in the chat that is about to
    /// be erased (there is no connection), so it is not acknowledged and
    /// arrives afterwards.
    func testChatWhoseDeletionIsOwedIsNotShownOrWrittenUntilItIsErased() async throws {
        try await pair()
        try world.act { _, assistant, now in try assistant.post("before the deletion", now: now) }
        await until("shown") { await self.incoming(self.phone.rows).count == 1 }
        let bree = self.bree
        phone.chat.failNextErases(3)
        try await phone.host.deleteChat(assistant: bree)
        var rows = await phone.rows
        XCTAssertTrue(rows.isEmpty, "a chat whose deletion is owed is still shown")
        var snapshot = await phone.snapshot
        XCTAssertFalse(snapshot.chatLoaded, "a chat whose deletion is owed is read")
        XCTAssertEqual(snapshot.phase, .paired, "deleting the chat ended the pairing")
        XCTAssertEqual(stored(bree).map(\.text), ["before the deletion"], "the test's erase did not fail")
        XCTAssertEqual(owed(), [bree])

        do {
            try await phone.host.say("typed while the deletion is owed")
            XCTFail("a text was taken into a chat whose deletion is owed")
        } catch {}
        try world.act { _, assistant, now in try assistant.post("said while the deletion is owed", now: now) }
        await never("an entry was stored in a chat whose deletion is owed") {
            self.stored(bree).contains { $0.text == "said while the deletion is owed" }
        }

        // Another run of the app, the erase still failing: the same.
        await phone.restart()
        rows = await phone.rows
        XCTAssertTrue(rows.isEmpty, "a chat whose deletion was owed when the app ended is shown by the next run")
        snapshot = await phone.snapshot
        XCTAssertFalse(snapshot.chatLoaded, "a chat whose deletion was owed when the app ended is read by the next run")
        XCTAssertEqual(snapshot.relaysUp, 0)
        XCTAssertEqual(stored(bree).map(\.text), ["before the deletion"], "the test's erase did not fail a second time")

        // It is done when it can be (the third try fails too).
        await phone.pass(seconds: 2)
        XCTAssertEqual(owed(), [bree])
        await until("erased, the chat is read again") {
            await self.phone.pass(seconds: 2)
            let snapshot = await self.phone.snapshot
            return snapshot.chatLoaded && snapshot.reconciled
        }
        XCTAssertTrue(owed().isEmpty)
        // What was said meanwhile arrives now, into the chat after the deletion.
        await until("the entry arrives") {
            await self.phone.pass(seconds: 1)
            return await self.phone.rows.map(\.text) == ["said while the deletion is owed"]
        }
        XCTAssertEqual(stored(bree).map(\.text), ["said while the deletion is owed"])
    }

    /// A text that is still on its way when the user deletes its chat was
    /// sent: it stays in the link's file, reaches the computer, and is
    /// answered (the question before the deletion says so). It does not
    /// come back as a row of the chat, in this run or the next.
    func testTextThatWasOnItsWayWhenItsChatWasDeletedReachesTheComputerAndDoesNotComeBack() async throws {
        try await pair()
        world.act { _, assistant, _ in assistant.echo = true }
        let bree = self.bree
        await offline()
        try await phone.host.say("on its way when the chat was deleted")
        var rows = await phone.rows
        XCTAssertEqual(outgoing(rows).map(\.state), [.queued])
        try await phone.host.deleteChat(assistant: bree)
        rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)
        XCTAssertTrue(stored(bree).isEmpty)
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.unanswered, 1, "the link's file let go of a text that was sent")

        world.setOffline(false)
        await until("the computer has it") {
            await self.phone.pass(seconds: 2)
            return self.world.texts == ["on its way when the chat was deleted"]
        }
        await until("answered") {
            await self.phone.pass(seconds: 1)
            let snapshot = await self.phone.snapshot
            let rows = await self.phone.rows
            return snapshot.unanswered == 0 && rows.map(\.text) == ["Echo: on its way when the chat was deleted"]
        }
        rows = await phone.rows
        XCTAssertTrue(outgoing(rows).isEmpty, "a text of a deleted chat came back as a row")
        XCTAssertEqual(stored(bree).map(\.text), ["Echo: on its way when the chat was deleted"])
        await phone.restart()
        await pairedAndReconciled()
        rows = await phone.rows
        XCTAssertEqual(rows.map(\.text), ["Echo: on its way when the chat was deleted"])
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.unanswered, 0)
    }

    // MARK: A wipe the phone did not see

    /// The computer's data was deleted while this phone was not paired
    /// with it (it had been removed, its chat kept). A wipe erases the
    /// phone's copy: when the phone is paired with that assistant again,
    /// the new pairing is of a later wipe generation, and what the phone
    /// kept from before is not shown above the new chat and is erased
    /// (tried again after a failure). Another assistant's chat stays.
    func testChatFromBeforeAWipeThePhoneDidNotSeeIsNotShownAndIsErased() async throws {
        try await pair()
        try world.act { _, assistant, now in try assistant.post("from before the wipe", now: now) }
        await until("shown") { await self.incoming(self.phone.rows).count == 1 }
        let bree = self.bree
        let device = try XCTUnwrap(world.device?.key)
        try world.act { _, assistant, now in try assistant.unpair(device, now: now) }
        await until("removed") { await self.phone.snapshot.phase == .unpaired }
        XCTAssertEqual(phone.kept.map(\.text), ["from before the wipe"])
        let other = try keepAChatOfAnotherAssistant()

        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        phone.chat.failNextErases(1)
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        let snapshot = await phone.snapshot
        XCTAssertGreaterThan(snapshot.scope?.wipe ?? 0, 0, "the test's wipe did not reach the new pairing")
        XCTAssertEqual(phone.shelf?.assistant, bree)
        XCTAssertTrue(phone.kept.isEmpty, "a chat from before a wipe is shown above the new pairing's")
        XCTAssertEqual(stored(bree).map(\.text), ["from before the wipe"], "the test's erase did not fail")

        await until("what is from before the wipe is erased") {
            await self.phone.pass(seconds: 2)
            return self.stored(bree).isEmpty
        }
        XCTAssertEqual(stored(other).map(\.text), ["another assistant's chat"])
        try world.act { _, assistant, now in try assistant.post("after the wipe", now: now) }
        await until("shown") { await self.phone.rows.map(\.text) == ["after the wipe"] }
        XCTAssertTrue(phone.kept.isEmpty)
        XCTAssertEqual(stored(bree).map(\.text), ["after the wipe"])
    }

    // MARK: The interface's side

    /// "Forget" that did not end the pairing (the chat could not be
    /// written), and "delete this chat" whose request could not be
    /// recorded, are said, once, until the user has seen it. One that was
    /// done, or that was meant for an assistant the phone is not paired
    /// with, says nothing.
    func testForgetOrDeleteThatWasNotDoneIsSaid() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        try world.act { _, assistant, now in try assistant.post("the chat", now: now) }
        await until("shown") { await self.incoming(self.phone.rows).count == 1 }
        hop.run()
        let bree = self.bree
        XCTAssertNil(front.complaint)

        phone.chat.failNextEndings(1)
        front.forget(assistant: bree)
        await done(front)
        hop.run()
        XCTAssertEqual(front.complaint, .notForgotten(assistant: bree), "a forget that did nothing was not said")
        XCTAssertEqual(front.snapshot.phase, .paired)
        XCTAssertTrue(phone.recorder.problems.contains { $0.contains("the pairing stands") }, "a refused end of a pairing left no line for the log")
        front.acknowledge()
        XCTAssertNil(front.complaint)

        // Meant for an assistant the phone is not paired with: nothing to say.
        front.forget(assistant: String(repeating: "c", count: 64))
        await done(front)
        hop.run()
        XCTAssertNil(front.complaint)

        phone.chat.failNextOwes(1)
        front.delete(assistant: bree)
        await done(front)
        hop.run()
        XCTAssertEqual(front.complaint, .notDeleted(assistant: bree), "a deletion that could not be recorded was not said")
        XCTAssertEqual(stored(bree).map(\.text), ["the chat"])
        front.acknowledge()

        // Done: nothing is said.
        front.delete(assistant: bree)
        await done(front)
        hop.run()
        XCTAssertNil(front.complaint)
        XCTAssertTrue(stored(bree).isEmpty)
        front.forget(assistant: bree)
        await done(front)
        hop.run()
        XCTAssertNil(front.complaint)
        XCTAssertNil(front.scope)
    }

    /// "Remove this computer", for one of its assistants. A chat that
    /// cannot be written now is kept and its pairing stands. The same
    /// request can be made again until it is done, and after that too (the
    /// app was closed before it noted that it was): never for a pairing
    /// other than the one it was made about.
    @MainActor
    func testRemovingAnAssistantCanBeAskedAgainUntilItIsDone() async throws {
        final class Answer { var value: Bool? }
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        try world.act { _, assistant, now in try assistant.post("the chat", now: now) }
        await until("shown") { await self.incoming(self.phone.rows).count == 1 }
        hop.run()
        let bree = self.bree
        let device = try XCTUnwrap(front.pairing(with: bree))
        func remove(_ device: String, erase: Bool) async -> Bool? {
            let answer = Answer()
            let work = Task { @MainActor in answer.value = await front.remove(assistant: bree, device: device, erase: erase) }
            await until("answered") {
                hop.run()
                return answer.value != nil
            }
            await work.value
            return answer.value
        }

        phone.chat.failNextEndings(1)
        var done = await remove(device, erase: false)
        XCTAssertEqual(done, false)
        XCTAssertEqual(front.complaint, .notForgotten(assistant: bree))
        XCTAssertEqual(front.snapshot.phase, .paired)
        XCTAssertEqual(stored(bree).map(\.text), ["the chat"])

        done = await remove(String(repeating: "e", count: 64), erase: true)
        XCTAssertEqual(done, true)
        XCTAssertEqual(front.snapshot.phase, .paired)
        XCTAssertEqual(stored(bree).map(\.text), ["the chat"])

        for _ in 0..<2 {
            done = await remove(device, erase: false)
            XCTAssertEqual(done, true)
            XCTAssertNil(front.scope)
            XCTAssertEqual(stored(bree).map(\.text), ["the chat"])
        }
        // What another pairing left is never erased for this one, also while
        // the chat on the screen is another assistant's.
        let other = try keepAChatOfAnotherAssistant()
        front.view(assistant: other)
        await self.done(front)
        hop.run()
        XCTAssertEqual(front.shelf?.assistant, other)
        done = await remove(String(repeating: "e", count: 64), erase: true)
        XCTAssertEqual(done, true)
        XCTAssertEqual(stored(bree).map(\.text), ["the chat"])
        for _ in 0..<2 {
            done = await remove(device, erase: true)
            XCTAssertEqual(done, true)
            XCTAssertTrue(stored(bree).isEmpty)
        }
        XCTAssertEqual(stored(other).count, 1)
    }

    /// What is shown as the chat with an assistant: what the phone keeps
    /// of that assistant, and, only when the phone is paired with that
    /// very assistant, the chat of the pairing and what is held for it.
    /// Never a row, or a held text, of another assistant.
    func testWhatIsShownAsAnAssistantsChatIsThatAssistantsAndNoOthers() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        try world.act { _, assistant, now in try assistant.post("of the pairing", now: now) }
        await until("shown") { await self.incoming(self.phone.rows).count == 1 }
        let bree = self.bree
        let other = try keepAChatOfAnotherAssistant()
        hop.run()
        // A text that could not be written: held for the pairing's chat.
        phone.chat.failNextAdds(1)
        XCTAssertNotNil(front.send("held as not sent"))
        await done(front)
        hop.run()

        var shown = front.display(for: bree)
        XCTAssertTrue(shown.kept.isEmpty)
        XCTAssertEqual(shown.live.map(\.text), ["of the pairing"])
        XCTAssertEqual(shown.extras.map(\.text), ["held as not sent"])
        shown = front.display(for: other)
        XCTAssertTrue(shown.kept.isEmpty && shown.live.isEmpty && shown.extras.isEmpty, "something is shown for an assistant whose chat was not read")

        // The user looks at the other assistant's chat.
        front.view(assistant: other)
        await done(front)
        hop.run()
        XCTAssertEqual(front.shelf?.assistant, other)
        shown = front.display(for: other)
        XCTAssertEqual(shown.kept.map(\.text), ["another assistant's chat"])
        XCTAssertTrue(shown.live.isEmpty, "the chat of the pairing is shown as another assistant's")
        XCTAssertTrue(shown.extras.isEmpty, "a text held for the pairing's chat is shown in another assistant's")
        shown = front.display(for: bree)
        XCTAssertTrue(shown.kept.isEmpty, "what the phone keeps of one assistant is shown as another's")
        XCTAssertEqual(shown.live.map(\.text), ["of the pairing"])
        XCTAssertEqual(shown.extras.map(\.text), ["held as not sent"])
    }

    // MARK: The pairing code as it is pasted

    /// A code pasted twice, or broken by a line end in the middle (copied
    /// from a narrow window), is not a pairing code: refused in those
    /// words, nothing saved. Blanks and line ends around it are not part
    /// of it.
    func testPairingCodePastedTwiceOrBrokenIsRefusedAndBlanksAroundItAreNot() async throws {
        await phone.host.start()
        let good = try world.offer()
        let half = good.index(good.startIndex, offsetBy: good.count / 2)
        for pasted in [good + good, good + "\n" + good, good[..<half] + "\n" + good[half...], good[..<half] + " " + good[half...]] {
            do {
                try await phone.host.pair(payload: String(pasted))
                XCTFail("taken as a pairing code: \(pasted.prefix(40))")
            } catch {
                XCTAssertEqual(error as? PhoneHost.Refusal, .code)
            }
        }
        XCTAssertEqual(phone.keys.saves, 0)
        XCTAssertEqual(phone.disk.saves, 0)
        let snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
        try await phone.host.pair(payload: "\r\n \t" + good + "\t \r\n")
        await pairedAndReconciled()
    }
}
