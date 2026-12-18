import BrigliaLink
import SQLite3
import XCTest

/// Codex's review of the app's second slice (2026-11-17): seven
/// findings, R1 to R5 here (R6 and R7 need calls the product did not have:
/// `RoundTwoSeamTests`). Each test is written against the product as it
/// was reviewed, and fails on it (the original test log
/// has the run): it is the finding's reproduction and the fix's check.
///
/// - **R1** a database of a layout this build does not know is never
///   removed, whatever its number (11 and 26 are SQLite's "corrupt" and
///   "not a database"); a database SQLite finds damaged is not removed
///   either;
/// - **R2** what the phone kept from before a wipe it did not see stays
///   owed, and unseen, when the pairing that found it ends before it is
///   erased, and when its rows were deleted and the file could not be
///   cleaned before the app ended;
/// - **R3** a farewell that could not be written down while the phone
///   still asks is not forgotten at the relay, and is taken after a
///   restart;
/// - **R4** a request to delete a chat that was written and reported a
///   failure is a request; one of which that is not known holds the chat
///   until it is; no chat is opened before the list was read;
/// - **R5** what the host and the interface hold of a chat in memory
///   goes when its deletion is asked or its erase is owed, whether or not
///   the store can be read at that moment.
final class RoundTwoTests: XCTestCase {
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

    private func owed() -> [String] {
        guard case .value(let assistants) = phone.chat.inner.owed() else {
            XCTFail("the deletions that are owed cannot be read")
            return []
        }
        return assistants
    }

    private func done(_ front: ChatFront) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            front.onHost { _ in continuation.resume() }
        }
    }

    private var file: LinkFileProbe.Contents? { LinkFileProbe.read(phone.disk.load(.app)) }

    private func pairedAndReconciled() async {
        await until("paired and reconciled") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
    }

    private func pair() async throws {
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
    }

    /// Wraps the relay holds for the phone's key of this moment.
    private func wrapsForThePhone() -> Int {
        guard let key = phone.keys.current?.publicKey.hex else { return 0 }
        return world.act { room, _, _ in
            room.relay.storedEvents.filter { event in event.tags.contains { $0.count >= 2 && $0[0] == "p" && LinkText.same($0[1], key) } }.count
        }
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

    /// A phone that was paired with Bree, has a chat of that pairing, and
    /// was removed on the computer plainly: the chat stays on the phone.
    private func aChatKeptOfAnEarlierPairing(_ text: String = "of the first pairing") async throws {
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

    /// The phone asks to be paired again while the computer is off: the
    /// request is at the relay, the phone says "connecting…".
    private func askingWhileTheComputerIsOff() async throws -> LinkPublicKey {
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
    /// the way. The computer has the phone; the phone still asks.
    /// `answers`: how many copies of the request wait at the relay (the
    /// computer answers each, and each answer is lost).
    private func theComputerTakesTheRequestAndItsAnswerIsLost(_ device: LinkPublicKey, answers: Int = 1) async {
        world.act { room, assistant, now in
            room.relay.faults.loseNext = answers
            assistant.start(now: now)
        }
        let has = world.act { _, assistant, _ in assistant.devices.contains { LinkText.same($0.key.hex, device.hex) } }
        XCTAssertTrue(has, "the test's computer did not take the request")
        XCTAssertEqual(world.act { room, _, _ in room.relay.faults.loseNext }, 0, "the test's relay lost nothing")
        await never("the answer reached the phone") { await self.phone.snapshot.phase != .pairing }
    }

    /// The app is ended while it says "connecting…"; then the computer
    /// comes on, takes the request and answers.
    private func theAppEndsAndTheComputerTakesTheRequest(_ device: LinkPublicKey) async {
        await phone.replaceHostWithoutStarting()
        world.act { _, assistant, now in assistant.start(now: now) }
        let has = world.act { _, assistant, _ in assistant.devices.contains { LinkText.same($0.key.hex, device.hex) } }
        XCTAssertTrue(has, "the test's computer did not take the request")
    }

    // MARK: R1. A database this build cannot read is not removed

    private func temporaryURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-round2-\(UUID().uuidString)", isDirectory: true)
        try DurableFile.prepareDirectory(directory)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("chat.sqlite")
    }

    private func count(_ sql: String, in url: URL) -> Int64? {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close_v2(handle)
            return nil
        }
        defer { sqlite3_close_v2(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_int64(statement, 0)
    }

    /// A database of a layout this build does not know holds what another
    /// build wrote, maybe every assistant's chat. An erase on it throws
    /// and removes nothing, **whatever the layout's number is**: 11 is
    /// SQLite's code for "corrupt" and 26 its code for "not a database",
    /// and a layout must never be taken for either. (Found by Codex: the
    /// store reported the layout as an error code, and the erase read
    /// that code as SQLite's and removed the whole file.)
    func testChatOfALayoutThisBuildDoesNotKnowIsNeverRemovedWhateverItsNumber() throws {
        for layout in [11, 26, 1, 5, 99] {
            let url = try temporaryURL()
            var handle: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(handle, "CREATE TABLE rows (position INTEGER PRIMARY KEY, assistant TEXT, body TEXT)", nil, nil, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(handle, "INSERT INTO rows (assistant, body) VALUES ('other', 'of a build that knows this layout')", nil, nil, nil), SQLITE_OK)
            XCTAssertEqual(sqlite3_exec(handle, "PRAGMA user_version = \(layout)", nil, nil, nil), SQLITE_OK)
            sqlite3_close(handle)

            let store = SQLiteChatStore(url: url)
            let asked = String(repeating: "a", count: 64)
            guard case .unreadable = store.rows(of: asked) else { return XCTFail("a chat of layout \(layout) was read") }
            XCTAssertThrowsError(try store.erase(assistant: asked), "an erase on a database of layout \(layout) was reported as done")
            XCTAssertThrowsError(try store.erase(assistant: asked, before: 1), "an erase on a database of layout \(layout) was reported as done")
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "an erase removed a database of layout \(layout)")
            XCTAssertEqual(
                count("SELECT count(*) FROM rows WHERE assistant = 'other'", in: url), 1,
                "an erase took what a database of layout \(layout) held of another assistant")
            XCTAssertEqual(count("PRAGMA user_version", in: url), Int64(layout))
            guard case .unreadable = store.rows(of: asked) else { return XCTFail("after an erase a database of layout \(layout) is read") }
        }
    }

    /// A database that SQLite finds damaged is still a database, and what
    /// it holds of the other assistants may still be read by a repair: an
    /// erase on it throws (it stays owed) and the file is left. Only a
    /// file that is not a database at all is removed whole
    /// (`StoreAndHubTests.testChatThatCannotBeReadIsNotAnEmptyChatAndCanBeErased`).
    func testDamagedDatabaseIsNotRemovedByAnErase() throws {
        let url = try temporaryURL()
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
        do {
            let store = SQLiteChatStore(url: url)
            for (assistant, text) in [(a, "of the chat to erase"), (b, "another assistant's chat")] {
                try store.add(ChatRow(
                    localID: UUID().uuidString, scope: ChatScope(assistant: assistant, device: String(repeating: "d", count: 64), wipe: 0),
                    direction: .incoming, number: 1, itemID: "m", role: "assistant", kind: .text, text: text, sentAt: 1, state: .shown,
                    code: nil))
            }
        }
        // Everything is in the file itself (the log is emptied), then one
        // byte of the first page says something no page can say.
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)
        var bytes = Array(try Data(contentsOf: url))
        let good = bytes[100]
        bytes[100] = 0xFF
        try Data(bytes).write(to: url)
        for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        // The test's damage is what SQLite calls corrupt (and not "not a database").
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let said = sqlite3_exec(handle, "SELECT count(*) FROM sqlite_master", nil, nil, nil)
        sqlite3_close(handle)
        XCTAssertEqual(said, SQLITE_CORRUPT, "the test's damage is not what SQLite calls a damaged database")

        let store = SQLiteChatStore(url: url)
        guard case .unreadable = store.rows(of: b) else { return XCTFail("a damaged database was read as a chat") }
        XCTAssertThrowsError(try store.erase(assistant: a), "an erase on a damaged database was reported as done")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "an erase removed a damaged database, every other assistant's chat with it")
        // Repaired (the byte put back), the other assistant's chat is there.
        var after = Array(try Data(contentsOf: url))
        XCTAssertEqual(after.count, bytes.count)
        after[100] = good
        try Data(after).write(to: url)
        XCTAssertEqual(count("SELECT count(*) FROM rows WHERE assistant = '\(b)'", in: url), 1, "an erase took another assistant's chat")
    }

    // MARK: R2. What is from before a wipe stays owed

    /// The computer was wiped while this phone was not paired with it; the
    /// phone is paired again (a later wipe generation), and the erase of
    /// what it kept from before fails once. Before it is tried again the
    /// user forgets the assistant. The link's file forgets the generation
    /// with the pairing: the duty must not go with it. What is from
    /// before the wipe is not shown again, in this run or the next, and
    /// is erased with no pairing at all. (Found by Codex: the duty was in
    /// memory, bound to the pairing; after "forget" the old rows were
    /// back on the screen and stayed.)
    func testWhatIsFromBeforeAWipeStaysOwedAndUnseenWhenThePairingEndsBeforeItIsErased() async throws {
        try await aChatKeptOfAnEarlierPairing("from before the wipe")
        let bree = self.bree
        let other = try keepAChatOfAnotherAssistant()
        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        phone.chat.failNextErases(1)
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        var snapshot = await phone.snapshot
        XCTAssertGreaterThan(snapshot.scope?.wipe ?? 0, 0, "the test's wipe did not reach the new pairing")
        XCTAssertTrue(phone.kept.isEmpty, "a chat from before a wipe is shown above the new pairing's")
        XCTAssertEqual(stored(bree).map(\.text), ["from before the wipe"], "the test's erase did not fail")

        // Before the erase is tried again: "forget".
        let result = await phone.host.forget()
        XCTAssertEqual(result, .ended)
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
        XCTAssertEqual(phone.shelf?.assistant, bree)
        XCTAssertTrue(phone.kept.isEmpty, "after the pairing ended, what is from before the wipe is shown again")
        XCTAssertEqual(stored(bree).map(\.text), ["from before the wipe"], "the test's erase was tried again too early")

        // Another run of the app, still not paired: not shown, and erased.
        await phone.restart()
        XCTAssertTrue(phone.kept.isEmpty, "the next run shows what is from before the wipe")
        await until("what is from before the wipe is erased with no pairing") {
            await self.phone.pass(seconds: 2)
            return self.stored(bree).isEmpty
        }
        XCTAssertTrue(phone.kept.isEmpty)
        XCTAssertEqual(stored(other).map(\.text), ["another assistant's chat"])
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.known.map(\.assistant).sorted(), [bree, other].sorted(), "the assistant is no longer one the phone knows")
    }

    /// The same when the computer removes the phone (plainly) before the
    /// erase was tried again: the removal's save ends the pairing, and
    /// the duty is the store's by then.
    func testWhatIsFromBeforeAWipeStaysOwedWhenTheComputerRemovesThePhoneBeforeItIsErased() async throws {
        try await aChatKeptOfAnEarlierPairing("from before the wipe")
        let bree = self.bree
        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        phone.chat.failNextErases(1)
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        XCTAssertEqual(stored(bree).map(\.text), ["from before the wipe"], "the test's erase did not fail")
        let device = try XCTUnwrap(phone.keys.current?.publicKey)
        try world.act { _, assistant, now in try assistant.unpair(device, now: now) }
        await until("removed") { await self.phone.snapshot.phase == .unpaired }
        XCTAssertTrue(phone.kept.isEmpty, "after the removal, what is from before the wipe is shown again")
        await until("erased with no pairing") {
            await self.phone.pass(seconds: 2)
            return self.stored(bree).isEmpty
        }
    }

    /// Finding what is from before a wipe does not wait for that
    /// assistant's chat to be the one on the screen. The user asks to be
    /// paired again with a wiped computer that is off, looks at another
    /// chat the phone keeps meanwhile, and the computer answers: what the
    /// phone kept from before the wipe is erased all the same. (It was
    /// found only when the kept rows of that very assistant were read to
    /// be shown.)
    func testWhatIsFromBeforeAWipeIsErasedWhateverChatIsOnTheScreen() async throws {
        try await aChatKeptOfAnEarlierPairing("from before the wipe")
        let bree = self.bree
        let other = try keepAChatOfAnotherAssistant()
        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        world.act { _, assistant, _ in assistant.stop() }
        try await phone.host.pair(payload: try world.offer())
        // While the computer does not answer, the user looks at another chat.
        await phone.host.view(assistant: other)
        XCTAssertEqual(phone.shelf?.assistant, other)
        world.act { _, assistant, now in assistant.start(now: now) }
        await pairedAndReconciled()
        XCTAssertEqual(phone.shelf?.assistant, other, "the test's other chat is not the one on the screen")
        await until("what is from before the wipe is erased while another chat is on the screen") {
            await self.phone.pass(seconds: 2)
            return self.stored(bree).isEmpty
        }
        XCTAssertEqual(stored(other).map(\.text), ["another assistant's chat"])
    }

    /// The rows from before the wipe are deleted, and the file cannot be
    /// cleaned of them (another connection still reads the log); then the
    /// app ends. "Nothing left to delete" is not "it was erased": the next
    /// run must finish the work, so that what was deleted is not readable
    /// in the database's files. (Found by Codex: the next run found no
    /// such row, so it owed nothing, and the log kept the text.)
    func testEraseOfWhatIsFromBeforeAWipeThatDeletedAndCouldNotCleanIsFinishedByTheNextRun() async throws {
        let secret = "FROM-BEFORE-THE-WIPE-\(UUID().uuidString)"
        try await aChatKeptOfAnEarlierPairing(secret)
        let bree = self.bree
        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        let url = phone.directory.appendingPathComponent("chat.sqlite")
        func onDisk() -> Bool {
            ["", "-wal"].contains { suffix in
                (try? Data(contentsOf: URL(fileURLWithPath: url.path + suffix)))?.range(of: Data(secret.utf8)) != nil
            }
        }
        XCTAssertTrue(onDisk(), "the test's text is not in the database's files to begin with")

        // Another connection reads: the log cannot be emptied meanwhile.
        var reader: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &reader, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close_v2(reader) }
        XCTAssertEqual(sqlite3_exec(reader, "BEGIN; SELECT count(*) FROM rows", nil, nil, nil), SQLITE_OK)

        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        await until("the rows from before the wipe are deleted") { self.stored(bree).isEmpty }
        XCTAssertGreaterThanOrEqual(phone.chat.purgesTried, 1)
        XCTAssertTrue(onDisk(), "the test's reader did not keep the log from being emptied")

        // The app ends; the reader lets go; the next run.
        let tried = phone.chat.purgesTried
        await phone.host.stop()
        XCTAssertEqual(sqlite3_exec(reader, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        await phone.restart()
        await pairedAndReconciled()
        await until("the next run finished the erase", timeout: 20) {
            await self.phone.pass(seconds: 2)
            return !onDisk()
        }
        XCTAssertGreaterThan(phone.chat.purgesTried, tried, "the next run did not ask for the erase again")
        XCTAssertTrue(stored(bree).isEmpty)
    }

    // MARK: R3. A farewell that could not be written down while the phone still asks

    /// The computer took the request, its answer was lost, and its owner
    /// removes the phone with erase. The phone's save of that farewell
    /// fails and writes nothing; the phone goes on asking. Then the app
    /// is ended before it asks again. After a restart the request is left
    /// over and says nothing, so nobody tells it again: the wrap at the
    /// relay is the one copy. The host must not have asked the relay to
    /// forget it. (Found by Codex: it did, five seconds later, and the
    /// chat the phone kept was never erased.)
    func testFarewellThatCouldNotBeWrittenDownWhileThePhoneStillAsksIsKeptAtTheRelayAndTakenAfterARestart() async throws {
        try await aChatKeptOfAnEarlierPairing()
        let bree = self.bree
        let device = try await askingWhileTheComputerIsOff()
        // The phone's first repeat of its request (five seconds after the
        // request), while the computer is still off: the next repeat is
        // fifteen seconds away. (A second lost answer cannot be arranged
        // with the relay's fault: it loses the next publish of anyone, and
        // the phone publishes too.)
        let requests = world.act { room, _, _ in room.relay.storedCount }
        await phone.pass(seconds: 6)
        await until("the phone asked again") { self.world.act { room, _, _ in room.relay.storedCount } > requests }
        // The computer comes on and takes the request; its answers to both
        // copies are lost.
        await theComputerTakesTheRequestAndItsAnswerIsLost(device, answers: 2)
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .pairing, "the test's answer reached the phone")

        // The farewell arrives, and cannot be written down.
        phone.disk.failNextSaves(1)
        let saves = phone.disk.saves
        try world.act { _, assistant, now in try assistant.unpair(device, erase: true, now: now) }
        await never("the request ended although the file is as it was") { await self.phone.snapshot.phase != .pairing }
        XCTAssertEqual(phone.disk.saves, saves)
        XCTAssertEqual(stored(bree).map(\.text), ["of the first pairing"])
        XCTAssertEqual(wrapsForThePhone(), 1, "the test's relay does not hold the farewell")

        // Time passes (less than to the next repeat): the relay is asked
        // to forget what was dealt with.
        await phone.pass(seconds: 3)
        await phone.pass(seconds: 3)
        await never("the relay was asked to forget a farewell that was not taken") { self.wrapsForThePhone() != 1 }
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .pairing, "the phone was told again in this run: the test shows nothing")

        // The app is ended before the phone asks again, and started.
        await phone.restart()
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
        await until("after the restart the farewell is taken and the chat is erased") {
            await self.phone.pass(seconds: 1)
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .unpaired && snapshot.assistant == nil && !snapshot.mustErase
        }
        XCTAssertTrue(stored(bree).isEmpty, "the chat of the earlier pairing is left after \"remove and erase\"")
        XCTAssertEqual(file?.duties, [])
    }

    // MARK: R4. A request to delete a chat whose write reported a failure

    /// The request is written and the write reports a failure. It is a
    /// request: read back, found, done. Nothing the assistant says
    /// afterwards is stored and acknowledged into a chat that the next
    /// run would erase. (Found by Codex: the host took the failure for
    /// "not written", left the chat live, and the next run erased what
    /// had been acknowledged since.)
    func testRequestToDeleteAChatThatWasWrittenAndReportedAFailureIsDoneAndNothingIsAcknowledgedIntoAChatThatWillBeErased() async throws {
        try await pair()
        try world.act { _, assistant, now in try assistant.post("before the deletion", now: now) }
        await until("shown") { await self.phone.rows.count == 1 }
        let bree = self.bree

        phone.chat.failNextOwes(1, afterWriting: true)
        var refused: Error?
        do { try await phone.host.deleteChat(assistant: bree) } catch { refused = error }
        // What the assistant says next.
        try world.act { _, assistant, now in try assistant.post("said after the request", now: now) }
        await until("the entry was acknowledged") {
            await self.phone.pass(seconds: 1)
            return self.world.device.map { $0.acknowledged == $0.counter } == true
        }
        // The next run: what was acknowledged is in the chat.
        await phone.restart()
        await pairedAndReconciled()
        await phone.pass(seconds: 2)
        XCTAssertEqual(
            stored(bree).map(\.text), ["said after the request"],
            "an entry the phone acknowledged is not in the chat after the next start (or what was to be deleted still is)")
        XCTAssertNil(refused, "a request that was written was reported as not written")
        XCTAssertTrue(owed().isEmpty)
    }

    /// Not known whether the request is on the disk (the write reported a
    /// failure and the list cannot be read): the chat is held back until
    /// it is known (nothing is stored or acknowledged into it, there is no
    /// connection), and then the request is done. Whether the write had
    /// reached the disk or not: it is the user's request, and it is
    /// written again when the list can be read.
    func testRequestToDeleteAChatOfWhichItIsNotKnownWhetherItWasWrittenHoldsTheChatUntilItIsKnown() async throws {
        for reached in [true, false] {
            if !reached {
                await phone.host.stop()
                world = TestWorld(clock: ManualClock())
                phone = TestPhone(world: world)
            }
            try await pair()
            try world.act { _, assistant, now in try assistant.post("before the deletion", now: now) }
            await until("shown") { await self.phone.rows.count == 1 }
            let bree = self.bree

            phone.chat.failNextOwes(1, afterWriting: reached)
            phone.chat.setDutiesUnreadable(true)
            do {
                try await phone.host.deleteChat(assistant: bree)
                XCTFail("a request of which nothing is known was reported as done (reached the disk: \(reached))")
            } catch {}
            var snapshot = await phone.snapshot
            XCTAssertFalse(snapshot.chatLoaded, "a chat whose deletion may be owed is still read (reached the disk: \(reached))")
            var rows = await phone.rows
            XCTAssertTrue(rows.isEmpty, "a chat whose deletion may be owed is still shown")
            await until("no connection while it is not known") { self.world.connections == 0 }
            try world.act { _, assistant, now in try assistant.post("said while it is not known", now: now) }
            await phone.pass(seconds: 2)
            await never("an entry was stored in a chat whose deletion may be owed") {
                self.stored(bree).contains { $0.text == "said while it is not known" }
            }

            // The list can be read again: the request is done.
            phone.chat.setDutiesUnreadable(false)
            await until("deleted, and the chat is read again") {
                await self.phone.pass(seconds: 2)
                let snapshot = await self.phone.snapshot
                return snapshot.chatLoaded && snapshot.reconciled && !self.stored(bree).contains { $0.text == "before the deletion" }
            }
            XCTAssertTrue(owed().isEmpty)
            await until("what was said meanwhile arrives afterwards") {
                await self.phone.pass(seconds: 1)
                return await self.phone.rows.map(\.text) == ["said while it is not known"]
            }
            rows = await phone.rows
            snapshot = await phone.snapshot
            XCTAssertEqual(snapshot.phase, .paired)
        }
    }

    /// The list of requests to delete a chat cannot be read when the app
    /// starts. A request an earlier run recorded may be in it: no chat is
    /// opened, and there is no connection, until it was read. (Found by
    /// Codex: the chat was read before the list was asked for, and stayed
    /// open when the list could not be read.)
    func testNoChatIsOpenedBeforeTheListOfRequestsToDeleteWasRead() async throws {
        try await pair()
        try world.act { _, assistant, now in try assistant.post("the chat", now: now) }
        await until("shown") { await self.phone.rows.count == 1 }
        phone.chat.setDutiesUnreadable(true)
        await phone.restart()
        await phone.pass(seconds: 2)
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .paired)
        XCTAssertFalse(snapshot.chatLoaded, "a chat was opened before the list of requests to delete was read")
        XCTAssertEqual(world.connections, 0, "there is a connection before the list of requests to delete was read")
        phone.chat.setDutiesUnreadable(false)
        // (The host looks again on its own clock: the test's clock is moved.)
        await until("paired and reconciled once the list was read") {
            await self.phone.pass(seconds: 1)
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        snapshot = await phone.snapshot
        XCTAssertTrue(snapshot.chatLoaded)
        let rows = await phone.rows
        XCTAssertEqual(rows.map(\.text), ["the chat"])
    }

    /// The same class in the chat's custody: the end of a pairing is
    /// written to the chat and the write reports a failure. The save of
    /// the link's file is refused, so the pairing stands; what the rows
    /// say on the disk meanwhile ("not known what became of it") is not
    /// so, and the book in memory must not go on beside it: the chat is
    /// read again and its rows are settled from the link's file again.
    func testEndOfAPairingThatWasWrittenToTheChatAndReportedAFailureLeavesThePairingAndItsRowsAsTheyAre() async throws {
        try await pair()
        let bree = self.bree
        world.setOffline(true)
        world.dropConnections()
        await until("offline") { await self.phone.snapshot.relaysUp == 0 }
        try await phone.host.say("on its way")
        var rows = await phone.rows
        XCTAssertEqual(rows.map(\.state), [.queued])

        phone.chat.failNextEndings(1, afterWriting: true)
        let result = await phone.host.forget()
        XCTAssertEqual(result, .unchanged)
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .paired, "a pairing ended although its end could not be written to the chat")
        XCTAssertEqual(snapshot.unanswered, 1)
        rows = await phone.rows
        XCTAssertEqual(rows.map(\.state), [.queued])
        XCTAssertEqual(
            stored(bree).filter { $0.direction == .outgoing }.map(\.state), [.queued],
            "the row of a text the link still holds says something else on the disk than in memory")

        // The text is delivered and answered as ever.
        world.act { _, assistant, _ in assistant.echo = true }
        world.setOffline(false)
        await until("taken by the computer and answered") {
            await self.phone.pass(seconds: 2)
            return self.world.texts == ["on its way"] && self.stored(bree).contains { $0.direction == .outgoing && $0.state == .accepted }
        }
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .paired)
    }

    // MARK: R5. What is held in memory goes with the deletion or the erase

    /// A chat the phone keeps is on the screen; the store cannot be read;
    /// the user deletes that chat. The request is recorded (a write is
    /// not a read). What the host and the interface hold of the chat goes
    /// at that moment, although nothing can be read again. (Found by
    /// Codex: the rows that were read before stayed on the screen.)
    func testChatThatIsDeletedWhileTheStoreCannotBeReadIsNotShownAnyMore() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await aChatKeptOfAnEarlierPairing()
        let bree = self.bree
        hop.run()
        XCTAssertEqual(front.display(for: bree).kept.map(\.text), ["of the first pairing"], "the test's kept chat is not on the screen")
        XCTAssertEqual(front.known.map(\.assistant), [bree])

        phone.chat.setUnreadable(true)
        front.delete(assistant: bree)
        // At once, before the host has even got to it.
        XCTAssertTrue(front.display(for: bree).kept.isEmpty, "a chat whose deletion was asked is shown until the host answers")
        XCTAssertTrue(front.known.isEmpty, "a chat whose deletion was asked is listed until the host answers")
        await done(front)
        hop.run()
        XCTAssertEqual(owed(), [bree], "the test's request was not recorded")
        XCTAssertTrue(front.display(for: bree).kept.isEmpty, "a deleted chat is still on the screen: the store could not be read again")
        XCTAssertTrue(front.known.isEmpty, "a deleted chat is still listed")
        XCTAssertNil(phone.shelf, "the host still holds the rows of a chat whose deletion was asked")
        let snapshot = await phone.snapshot
        XCTAssertTrue(snapshot.known.isEmpty)
        XCTAssertNil(front.complaint)

        // And it is erased when the store can be read.
        phone.chat.setUnreadable(false)
        await until("erased") {
            await self.phone.pass(seconds: 2)
            return self.stored(bree).isEmpty && self.owed().isEmpty
        }
        hop.run()
        XCTAssertTrue(front.display(for: bree).kept.isEmpty)
    }

    /// The phone is paired again with an assistant it keeps a chat of
    /// (shown above the new pairing's). The computer removes it with
    /// erase while the store cannot be read: the erase is done (a write),
    /// and what is kept cannot be read again. The rows the host had read
    /// before are not shown any more.
    func testChatThatIsErasedWhileTheStoreCannotBeReadIsNotShownAnyMore() async throws {
        try await aChatKeptOfAnEarlierPairing()
        let bree = self.bree
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        XCTAssertEqual(phone.kept.map(\.text), ["of the first pairing"], "the test's kept chat is not above the new pairing's")
        let device = try XCTUnwrap(phone.keys.current?.publicKey)

        phone.chat.setUnreadable(true)
        try world.act { _, assistant, now in try assistant.unpair(device, erase: true, now: now) }
        await until("removed and erased") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .unpaired && !snapshot.mustErase
        }
        XCTAssertTrue(stored(bree).isEmpty, "the test's erase was not done")
        XCTAssertTrue(phone.kept.isEmpty, "rows of an erased chat are still held to be shown: the store could not be read again")
        let snapshot = await phone.snapshot
        XCTAssertTrue(snapshot.known.isEmpty, "an erased chat is still listed")
    }

    // MARK: Codex's notes

    /// "Forget" of a request that was left over, when its end cannot be
    /// saved: the leftover stands, and the answer says so. (It answered
    /// "ended": a leftover is `unpaired` before and after.)
    func testForgetOfALeftoverWhoseEndCouldNotBeSavedSaysItWasNotDone() async throws {
        try await aChatKeptOfAnEarlierPairing()
        let bree = self.bree
        _ = try await askingWhileTheComputerIsOff()
        await phone.restart()
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.assistant, bree)
        phone.disk.failNextSaves(1)
        var result = await phone.host.forget(expected: bree)
        XCTAssertEqual(result, .unchanged, "a forget that was not saved was reported as done")
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.assistant, bree)
        result = await phone.host.forget(expected: bree)
        XCTAssertEqual(result, .ended)
        snapshot = await phone.snapshot
        XCTAssertNil(snapshot.assistant)
    }

    /// The wait after a farewell that a leftover could not take belongs
    /// to that leftover. A new request that replaces it, and is itself
    /// left over at once (its save reported a failure after it replaced
    /// the file), is listened for at once, not after the wait of the one
    /// before.
    func testWaitOfALeftoverIsNotInheritedByTheRequestThatReplacesIt() async throws {
        try await aChatKeptOfAnEarlierPairing()
        let device = try await askingWhileTheComputerIsOff()
        await theAppEndsAndTheComputerTakesTheRequest(device)
        await phone.host.start()
        await until("the late answer was dealt with") {
            await self.phone.pass(seconds: 3)
            return self.wrapsForThePhone() == 0
        }
        // Three farewells in a row that cannot be written down: the wait
        // grows (1 s, 5 s, 15 s).
        let base = world.everOpened
        phone.disk.failNextSaves(3)
        try world.act { _, assistant, now in try assistant.unpair(device, erase: true, now: now) }
        await until("not taken: the phone stopped listening") { self.world.connections == 0 }
        await phone.pass(seconds: 2)
        await until("asked again, not taken again") { self.world.everOpened == base + 1 && self.world.connections == 0 }
        await phone.pass(seconds: 6)
        await until("asked a third time, not taken") { self.world.everOpened == base + 2 && self.world.connections == 0 }
        let opened = world.everOpened
        XCTAssertEqual(stored(bree).map(\.text), ["of the first pairing"], "the test's farewell was taken")

        // Another code; its save reports a failure after it replaced the file.
        phone.disk.failNextSaves(1, afterWriting: true)
        do {
            try await phone.host.pair(payload: try world.offer())
            XCTFail("the test's pairing was not refused")
        } catch {
            XCTAssertEqual(error as? PhoneHost.Refusal, .storage)
        }
        let snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
        XCTAssertEqual(snapshot.assistant, bree, "the test's request did not replace the file")
        XCTAssertNotEqual(phone.keys.current?.publicKey.hex, device.hex)
        // No time passes: it is listened for at once.
        await until("the new leftover is listened for at once", timeout: 3) { self.world.everOpened > opened && self.world.connections == 1 }
    }

    /// What is said about a "forget" of which it is not known what became
    /// (the save reported a failure and the file cannot be read back) is
    /// not "this phone is still connected": that is not known. When the
    /// host knows again, what is said follows it: nothing when the
    /// pairing ended, "still connected" when it stands.
    func testForgetOfWhichItIsNotKnownWhatBecameIsNotSaidToHaveFailed() async throws {
        for took in [true, false] {
            if !took {
                await phone.host.stop()
                world = TestWorld(clock: ManualClock())
                phone = TestPhone(world: world)
            }
            let hop = ManualHop()
            let front = phone.front(hop)
            try await pair()
            hop.run()
            let bree = self.bree
            phone.disk.failNextSaves(1, afterWriting: took, thenUnreadable: true)
            front.forget(assistant: bree)
            await done(front)
            hop.run()
            XCTAssertTrue(front.snapshot.indeterminate, "the test's storage can be read")
            XCTAssertNotNil(front.complaint, "a forget of which nothing is known says nothing")
            XCTAssertNotEqual(
                front.complaint, .notForgotten(assistant: bree),
                "\"still connected\" is said of a forget of which it is not known what became (took effect: \(took))")

            phone.disk.setUnreadable(false)
            await until("the host knows again") {
                await self.phone.pass(seconds: 2)
                return await !self.phone.snapshot.indeterminate
            }
            hop.run()
            if took {
                XCTAssertNil(front.scope)
                XCTAssertNil(front.complaint, "a complaint about a forget is still said after the pairing ended")
            } else {
                XCTAssertEqual(front.snapshot.phase, .paired)
                XCTAssertEqual(front.complaint, .notForgotten(assistant: bree))
            }
        }
    }

    /// A complaint that a pairing still stands is taken back when it no
    /// longer does (the computer removed the phone meanwhile).
    func testComplaintThatAPairingStandsGoesWhenThePairingEnded() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        hop.run()
        let bree = self.bree
        phone.chat.failNextEndings(1)
        front.forget(assistant: bree)
        await done(front)
        hop.run()
        XCTAssertEqual(front.complaint, .notForgotten(assistant: bree))
        let device = try XCTUnwrap(world.device?.key)
        try world.act { _, assistant, now in try assistant.unpair(device, now: now) }
        await until("removed") { await self.phone.snapshot.phase == .unpaired }
        hop.run()
        XCTAssertNil(front.complaint, "\"this phone is still connected\" is said after it was removed on the computer")
    }
}
