import BrigliaLink
import SQLite3
import XCTest

/// The pieces under `PhoneHost`: the files, the chat's database, the relay
/// hub's timing and the rule for which relays may be dialled.
final class StoreAndHubTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-store-\(UUID().uuidString)", isDirectory: true)
        try? DurableFile.prepareDirectory(directory)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Files

    func testDurableFileReadsWhatItWroteAndTellsAbsentFromUnreadable() throws {
        let url = directory.appendingPathComponent("app-link.json")
        guard case .absent = DurableFile.read(url) else { return XCTFail("a file that is not there is not absent") }
        try DurableFile.write(Array("one".utf8), to: url)
        try DurableFile.write(Array("two".utf8), to: url)
        guard case .value(let bytes) = DurableFile.read(url) else { return XCTFail("the file cannot be read") }
        XCTAssertEqual(bytes, Array("two".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        // No temporary file is left beside it.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["app-link.json"])
        // Something that is there and is not a readable file is not "absent".
        let blocked = directory.appendingPathComponent("blocked")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        guard case .unreadable = DurableFile.read(blocked) else { return XCTFail("a directory was read as a file or as absent") }
        // A write that cannot be done throws.
        XCTAssertThrowsError(try DurableFile.write([1], to: directory.appendingPathComponent("missing/file")))
        try DurableFile.remove(url)
        try DurableFile.remove(url)
        guard case .absent = DurableFile.read(url) else { return XCTFail("the removed file is still there") }
    }

    /// What a write leaves when the app ends between making its temporary
    /// copy and renaming it is found and removed; nothing else is.
    func testCopiesLeftByInterruptedWritesAreRemovedAndNothingElse() throws {
        let url = directory.appendingPathComponent("app-link.json")
        try DurableFile.write(Array("the document".utf8), to: url)
        let prefix = DurableFile.temporaryPrefix(of: url)
        let left = [prefix + UUID().uuidString + DurableFile.temporarySuffix, prefix + UUID().uuidString + DurableFile.temporarySuffix]
        for name in left { try Data("a complete copy, with a queued text".utf8).write(to: directory.appendingPathComponent(name)) }
        // Not such a copy: another file's, and files that only look alike.
        let others = [".chat.sqlite." + UUID().uuidString + ".tmp", "app-link.json.tmp", ".app-link.json.keep"]
        for name in others { try Data("x".utf8).write(to: directory.appendingPathComponent(name)) }
        try DurableFile.removeAbandoned(beside: url)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(names, (others + ["app-link.json"]).sorted())
        guard case .value(let bytes) = DurableFile.read(url) else { return XCTFail("the file itself is gone") }
        XCTAssertEqual(bytes, Array("the document".utf8))
        // Nothing to remove, and a directory that is not there: done.
        try DurableFile.removeAbandoned(beside: url)
        try DurableFile.removeAbandoned(beside: directory.appendingPathComponent("missing/app-link.json"))
        // Through the link's storage.
        try Data("again".utf8).write(to: directory.appendingPathComponent(left[0]))
        try FileLinkStorage(directory: directory).removeAbandonedWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(left[0]).path))
    }

    func testLinkDirectoryIsKeptOutOfBackups() throws {
        let values = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testFileLinkStorage() throws {
        var storage = FileLinkStorage(directory: directory)
        guard case .absent = storage.load(.app) else { return XCTFail() }
        try storage.save(.app, [1, 2, 3])
        guard case .bytes(let bytes) = FileLinkStorage(directory: directory).load(.app) else { return XCTFail() }
        XCTAssertEqual(bytes, [1, 2, 3])
    }

    // MARK: The chat's database

    private func row(_ direction: ChatRow.Direction, number: Int64? = nil, item: String, text: String, state: ChatRow.State) -> ChatRow {
        ChatRow(
            localID: UUID().uuidString, scope: scope, direction: direction, number: number, itemID: item,
            role: direction == .incoming ? "assistant" : "user", kind: .text, text: text, sentAt: 1_800_000_000_000, state: state, code: nil)
    }

    private let assistant = String(repeating: "a", count: 64)
    private let other = String(repeating: "b", count: 64)
    private var scope: ChatScope { ChatScope(assistant: assistant, device: String(repeating: "d", count: 64), wipe: 0) }

    func testChatStoreKeepsOrderIsIdempotentAndSurvivesReopening() throws {
        let url = directory.appendingPathComponent("chat.sqlite")
        do {
            let store = SQLiteChatStore(url: url)
            guard case .value(let empty) = store.rows(of: assistant) else { return XCTFail() }
            XCTAssertTrue(empty.isEmpty)
            let mine = row(.outgoing, item: "aa", text: "question", state: .draft)
            try store.add(mine)
            try store.add(mine)
            let answer = row(.incoming, number: 1, item: "bb", text: "answer", state: .shown)
            try store.add(answer)
            // The same number again, as another row: nothing changes.
            try store.add(row(.incoming, number: 1, item: "bb", text: "answer again", state: .shown))
            var elsewhere = row(.incoming, number: 1, item: "cc", text: "another chat", state: .shown)
            elsewhere.scope.assistant = other
            try store.add(elsewhere)
            try store.setState(.queued, code: nil, itemID: "aa", scope: scope)
            try store.setState(.refused, code: "unsent", itemID: "aa", scope: scope)
        }
        let reopened = SQLiteChatStore(url: url)
        guard case .value(let rows) = reopened.rows(of: assistant) else { return XCTFail("the chat cannot be read after reopening") }
        XCTAssertEqual(rows.map(\.text), ["question", "answer"])
        XCTAssertEqual(rows.map(\.state), [.refused, .shown])
        XCTAssertEqual(rows.first?.code, "unsent")
        XCTAssertEqual(rows.map(\.number), [nil, 1])
        XCTAssertEqual(rows.map(\.scope), [scope, scope])
        // A state change never touches an incoming row with the same id,
        // and a change that changed no row is not reported as done.
        XCTAssertThrowsError(try reopened.setState(.accepted, code: nil, itemID: "bb", scope: scope))
        XCTAssertThrowsError(try reopened.setState(.accepted, code: nil, itemID: "no such item", scope: scope))
        XCTAssertThrowsError(try reopened.resubmit(localID: "no such row", itemID: "dd", scope: scope))
        guard case .value(let unchanged) = reopened.rows(of: assistant) else { return XCTFail() }
        XCTAssertEqual(unchanged.map(\.state), [.refused, .shown])
        // Submitted again as a new item: another id, and nothing else. The
        // row says what it said (what is known does not change by asking).
        try reopened.setState(.unknown, code: ChatRow.uncertain, itemID: "aa", scope: scope)
        try reopened.resubmit(localID: rows[0].localID, itemID: "dd", scope: scope)
        guard case .value(let again) = reopened.rows(of: assistant) else { return XCTFail() }
        XCTAssertEqual(again.map(\.itemID), ["dd", "bb"])
        XCTAssertEqual(again.map(\.state), [.unknown, .shown], "asking to send a text again changed what its row says")
        XCTAssertNil(again[0].code)

        try reopened.erase(assistant: assistant)
        try reopened.erase(assistant: assistant)
        guard case .value(let erased) = reopened.rows(of: assistant), case .value(let kept) = reopened.rows(of: other) else { return XCTFail() }
        XCTAssertTrue(erased.isEmpty)
        XCTAssertEqual(kept.map(\.text), ["another chat"])
        try reopened.erase(assistant: other)
        guard case .value(let nothing) = reopened.rows(of: other) else { return XCTFail() }
        XCTAssertTrue(nothing.isEmpty)
        // The erased text is not left in the database's files.
        for suffix in ["", "-wal"] {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: url.path + suffix)) {
                XCTAssertNil(data.range(of: Data("question".utf8)), "an erased text is still in chat.sqlite\(suffix)")
            }
        }
    }

    /// A text is stored byte for byte, whatever it holds: U+0000 (which
    /// ends a C string), characters outside ASCII, nothing at all. Both
    /// kinds of row, across a reopening.
    func testChatStoreKeepsEveryByteOfATextAcrossReopening() throws {
        let url = directory.appendingPathComponent("chat.sqlite")
        let texts = ["before\u{0}after", "\u{0}", "", "è 日本語 🐴 \u{0} fine\u{0}", String(repeating: "lungo \u{0}", count: 20_000)]
        do {
            let store = SQLiteChatStore(url: url)
            for (index, text) in texts.enumerated() {
                try store.add(row(.outgoing, item: "out-\(index)", text: text, state: .queued))
                try store.add(row(.incoming, number: Int64(index + 1), item: "in-\(index)", text: text, state: .shown))
            }
            try store.setState(.refused, code: "co\u{0}de", itemID: "out-0", scope: scope)
        }
        let reopened = SQLiteChatStore(url: url)
        guard case .value(let rows) = reopened.rows(of: assistant) else { return XCTFail("the chat cannot be read after reopening") }
        let expected = texts.flatMap { [Array($0.utf8), Array($0.utf8)] }
        XCTAssertEqual(rows.map { Array($0.text.utf8) }, expected, "a text was not stored byte for byte")
        XCTAssertEqual(rows.first?.code.map { Array($0.utf8) }, Array("co\u{0}de".utf8))
        XCTAssertEqual(rows.map(\.itemID).prefix(2), ["out-0", "in-0"])
    }

    /// A database with another layout than this build's is "cannot be
    /// read" (never an empty chat, never rewritten). **It is not removed
    /// by an erase** (second slice, second session): it may hold the chats
    /// of several assistants, written by a build that knows the layout,
    /// and an erase is one assistant's. The erase throws, so it stays
    /// owed; the file is as it was.
    func testChatOfAnotherLayoutCannotBeReadAndIsNotRemovedByAnErase() throws {
        let url = directory.appendingPathComponent("chat.sqlite")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "CREATE TABLE rows (position INTEGER PRIMARY KEY, assistant TEXT, body TEXT)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "INSERT INTO rows (assistant, body) VALUES ('other', 'of a build that knows this layout')", nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)
        let store = SQLiteChatStore(url: url)
        guard case .unreadable = store.rows(of: assistant) else { return XCTFail("a chat of another layout was read") }
        XCTAssertThrowsError(try store.add(row(.outgoing, item: "aa", text: "t", state: .draft)))
        XCTAssertThrowsError(try store.erase(assistant: assistant), "an erase on a database of another layout was reported as done")
        guard case .unreadable = store.rows(of: assistant) else { return XCTFail("an erase replaced a database of another layout") }
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(handle, "SELECT count(*) FROM rows WHERE assistant = 'other'", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int64(statement, 0), 1, "an erase took what a database of another layout held")
    }

    /// A file that is not a database at all holds no chat any build could
    /// read: an erase removes it, and a chat can be started again.
    func testChatThatCannotBeReadIsNotAnEmptyChatAndCanBeErased() throws {
        let url = directory.appendingPathComponent("chat.sqlite")
        try Data("this is not a database, however long it is made to be".utf8).write(to: url)
        let store = SQLiteChatStore(url: url)
        guard case .unreadable = store.rows(of: "x") else { return XCTFail("a damaged database was read as a chat") }
        var stray = row(.outgoing, item: "aa", text: "t", state: .draft)
        stray.scope.assistant = "x"
        XCTAssertThrowsError(try store.add(stray))
        try store.erase(assistant: "x")
        guard case .value(let rows) = store.rows(of: "x") else { return XCTFail("after erasing, the chat cannot be started again") }
        XCTAssertTrue(rows.isEmpty)
    }

    // MARK: Small parts

    func testLeadingEntropyGivesTheChosenBytesFirst() {
        var entropy = LeadingEntropy(leading: [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(entropy.nextBytes(8), [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(entropy.nextBytes(4).count, 4)
    }

    func testLinkFileProbe() {
        let disk = MemoryDisk()
        XCTAssertEqual(LinkFileProbe.waitingItemIDs(in: MemoryLinkStorage(disk: disk)), [])
        try? disk.save(.app, Array(#"{"v":1,"erase":[],"items":[{"mid":"aa"},{"mid":"bb"}]}"#.utf8))
        XCTAssertEqual(LinkFileProbe.waitingItemIDs(in: MemoryLinkStorage(disk: disk)), ["aa", "bb"])
        // A file that does not say which erases are owed is not one this
        // reader knows: a save that ends a pairing could not be told from
        // one that ends it and erases its chat.
        try? disk.save(.app, Array(#"{"v":1,"items":[{"mid":"aa"}]}"#.utf8))
        XCTAssertNil(LinkFileProbe.waitingItemIDs(in: MemoryLinkStorage(disk: disk)))
        try? disk.save(.app, Array(#"{"v":1,"name":"Bree","erase":["k1"],"items":[]}"#.utf8))
        let read = LinkFileProbe.read(disk.load(.app))
        XCTAssertEqual(read?.duties, ["k1"])
        XCTAssertEqual(read?.name, "Bree")
        // A file of another version, or one that is not what the reader
        // expects, concludes nothing.
        try? disk.save(.app, Array(#"{"v":2,"erase":[],"items":[]}"#.utf8))
        XCTAssertNil(LinkFileProbe.waitingItemIDs(in: MemoryLinkStorage(disk: disk)))
        try? disk.save(.app, Array("garbage".utf8))
        XCTAssertNil(LinkFileProbe.waitingItemIDs(in: MemoryLinkStorage(disk: disk)))
        disk.setUnreadable(true)
        XCTAssertNil(LinkFileProbe.waitingItemIDs(in: MemoryLinkStorage(disk: disk)))
    }

    func testWhichRelaysMayBeDialled() throws {
        XCTAssertTrue(RelayDialRule.admits(try XCTUnwrap(RelayAddress("wss://relay.example.com"))))
        // Plain ws:// only to the loopback interface (and only in a debug
        // build, which this test bundle is).
        XCTAssertTrue(RelayDialRule.admits(try XCTUnwrap(RelayAddress("ws://127.0.0.1:7447"))))
        XCTAssertFalse(RelayDialRule.admits(try XCTUnwrap(RelayAddress("ws://relay.example.com"))))
        XCTAssertFalse(RelayDialRule.admits(try XCTUnwrap(RelayAddress("ws://192.168.1.10:7447"))))
        // What a release build does: the same rule with `debugBuild` false
        // (`RelayDialRule.debugBuild` is the only thing a build changes).
        XCTAssertTrue(RelayDialRule.admits(try XCTUnwrap(RelayAddress("wss://relay.example.com")), debugBuild: false))
        XCTAssertFalse(RelayDialRule.admits(try XCTUnwrap(RelayAddress("ws://127.0.0.1:7447")), debugBuild: false))
        XCTAssertFalse(RelayDialRule.admits(try XCTUnwrap(RelayAddress("ws://localhost:7447")), debugBuild: false))
        XCTAssertFalse(RelayDialRule.admits(try XCTUnwrap(RelayAddress("ws://relay.example.com")), debugBuild: false))
        XCTAssertEqual(RelayDialRule.url(of: try XCTUnwrap(RelayAddress("wss://relay.example.com/inbox")))?.absoluteString, "wss://relay.example.com:443/inbox")
    }

    /// A pairing code that names a relay this build may not dial is
    /// refused before anything is saved or erased.
    func testPairingCodeWithARelayThatMayNotBeDialledIsRefused() async throws {
        let world = TestWorld(clock: ManualClock())
        let phone = TestPhone(world: world)
        await phone.host.start()
        var entropy = SystemEntropy()
        let assistant = LinkSecretKey.generate(entropy: &entropy).publicKey
        let offer = try PairingOffer(
            assistant: assistant, relays: ["ws://relay.example.com"], secret: entropy.nextBytes(16), name: "Bree",
            expiresAt: world.clock.now().seconds + 600)
        do {
            try await phone.host.pair(payload: try offer.payload())
            XCTFail("a pairing with a plain ws:// relay on the network was begun")
        } catch let refusal as PhoneHost.Refusal {
            XCTAssertEqual(refusal, .relay)
        }
        XCTAssertEqual(phone.keys.saves, 0)
        XCTAssertEqual(phone.disk.saves, 0)
        XCTAssertEqual(world.everOpened, 0)
        await phone.host.stop()
    }

    // MARK: The relay hub

    private func hub(_ factory: ScriptedFactory, relays: Int = 1) -> (RelayHub, LinkSecretKey) {
        var entropy = SystemEntropy()
        let key = LinkSecretKey.generate(entropy: &entropy)
        let addresses = (0..<relays).compactMap { RelayAddress("ws://127.0.0.1:\(7000 + $0)") }
        return (RelayHub(addresses: addresses, identity: key, factory: factory, jitter: { 1 }, sink: { _, _, _ in true }), key)
    }

    /// Gives the hub its turns, as its owner does, until it wants none.
    private func turns(_ hub: RelayHub, at time: LinkTime) {
        var given = 0
        while hub.wantsTurn, given < 1_000 {
            hub.turn(now: time)
            given += 1
        }
    }

    private func at(_ seconds: Double) -> LinkTime {
        LinkTime(milliseconds: 1_800_000_000_000 + Int64(seconds * 1000))
    }

    func testHubDialsAgainWithGrowingWaitsAndNeverAfterItWasShut() throws {
        let factory = ScriptedFactory()
        let (hub, key) = hub(factory)
        hub.start(now: at(0))
        XCTAssertEqual(factory.sockets.count, 1)
        // Each connection fails at once: the waits are 1 s, 2 s, 4 s.
        _ = hub.socketEvent(line: 0, serial: 1, .closed, now: at(0))
        _ = hub.tick(now: at(0.9))
        XCTAssertEqual(factory.sockets.count, 1)
        _ = hub.tick(now: at(1))
        XCTAssertEqual(factory.sockets.count, 2)
        _ = hub.socketEvent(line: 0, serial: 2, .closed, now: at(1))
        _ = hub.tick(now: at(2.9))
        XCTAssertEqual(factory.sockets.count, 2)
        _ = hub.tick(now: at(3))
        XCTAssertEqual(factory.sockets.count, 3)
        _ = hub.socketEvent(line: 0, serial: 3, .closed, now: at(3))
        _ = hub.tick(now: at(6.9))
        XCTAssertEqual(factory.sockets.count, 3)
        // An event of a connection that is over changes nothing.
        XCTAssertTrue(hub.socketEvent(line: 0, serial: 1, .opened, now: at(6.9)).isEmpty)
        XCTAssertEqual(hub.upCount, 0)
        hub.shut()
        _ = hub.tick(now: at(60))
        XCTAssertEqual(factory.sockets.count, 3, "a relay was dialled after the hub was shut")
        XCTAssertTrue(hub.socketEvent(line: 0, serial: 3, .opened, now: at(60)).isEmpty)
        // A hub that was shut takes no work, and cannot be started again.
        var entropy = SystemEntropy()
        let recipient = LinkSecretKey.generate(entropy: &entropy).publicKey
        let rumor = try LinkEnvelope(body: .chat("late"), sentAt: at(60), messageID: "0011223344556677", number: 1, generation: 0, acknowledges: 0)
            .rumor(from: key.publicKey, to: recipient)
        hub.transmit(Transmission(recipient: recipient, rumor: rumor, delivery: .durable), now: at(60))
        XCTAssertEqual(hub.waiting, 0, "a hub that was shut kept a publish")
        XCTAssertFalse(hub.isOpen)
        hub.start(now: at(61))
        XCTAssertFalse(hub.isOpen, "a hub that was shut was started again")
        _ = hub.tick(now: at(120))
        XCTAssertEqual(factory.sockets.count, 3, "a hub that was shut dialled a relay after it was started again")
    }

    func testHubGivesUpAConnectionThatDoesNotOpenOrDoesNotAnswerPings() {
        let factory = ScriptedFactory()
        let (hub, _) = hub(factory)
        hub.start(now: at(0))
        _ = hub.tick(now: at(14))
        XCTAssertFalse(factory.sockets[0].closed)
        _ = hub.tick(now: at(15))
        XCTAssertTrue(factory.sockets[0].closed, "a connection that did not open in time was kept")
        _ = hub.tick(now: at(16))
        XCTAssertEqual(factory.sockets.count, 2)
        let events = hub.socketEvent(line: 0, serial: 2, .opened, now: at(16))
        guard case .connectivity(let up)? = events.first else { return XCTFail("no connectivity event") }
        XCTAssertEqual(up, 1)
        XCTAssertEqual(factory.sockets[1].sent.count, 1, "the subscription was not asked")
        XCTAssertTrue(factory.sockets[1].sent[0].hasPrefix(#"["REQ","briglia""#))
        // The relay says that was everything stored; pings every 30 s.
        _ = hub.socketEvent(line: 0, serial: 2, .text(Array(#"["EOSE","briglia"]"#.utf8)), now: at(16))
        _ = hub.tick(now: at(46))
        XCTAssertEqual(factory.sockets[1].pings, 1)
        _ = hub.socketEvent(line: 0, serial: 2, .pong, now: at(46))
        _ = hub.tick(now: at(76))
        XCTAssertEqual(factory.sockets[1].pings, 2)
        XCTAssertFalse(factory.sockets[1].closed)
        // No pong this time: the connection is given up at the next ping.
        let down = hub.tick(now: at(106))
        XCTAssertTrue(factory.sockets[1].closed)
        guard case .connectivity(let none)? = down.first else { return XCTFail("the loss was not reported") }
        XCTAssertEqual(none, 0)
    }

    func testHubMakesANewWrapWhenNoRelayAnswersAndStopsWhenOneAccepts() throws {
        let factory = ScriptedFactory()
        let (hub, key) = hub(factory, relays: 2)
        var entropy = SystemEntropy()
        let recipient = LinkSecretKey.generate(entropy: &entropy).publicKey
        let rumor = try LinkEnvelope(body: .chat("hello"), sentAt: at(0), messageID: "0011223344556677", number: 1, generation: 0, acknowledges: 0)
            .rumor(from: key.publicKey, to: recipient)
        hub.start(now: at(0))
        // Nothing is up: the publish waits and makes no wrap.
        hub.transmit(Transmission(recipient: recipient, rumor: rumor, delivery: .durable), now: at(0))
        XCTAssertEqual(hub.waiting, 1)
        XCTAssertTrue(factory.sockets.allSatisfy { $0.sent.isEmpty })
        // A relay comes up: the publish goes out at the hub's next turn.
        _ = hub.socketEvent(line: 0, serial: 1, .opened, now: at(1))
        XCTAssertTrue(events(factory.sockets[0]).isEmpty, "a wrap was made outside the hub's turn")
        turns(hub, at: at(1))
        let first = events(factory.sockets[0])
        XCTAssertEqual(first.count, 1)
        // It does not answer for 10 s: the wrap is given up there, and the
        // publish waits for its time (5 s) or for a relay to come up.
        _ = hub.tick(now: at(11))
        XCTAssertEqual(events(factory.sockets[0]).count, 1)
        XCTAssertEqual(hub.waiting, 1)
        // The second relay comes up: the publish goes out at once, to both,
        // as another wrap of the same rumor.
        _ = hub.socketEvent(line: 1, serial: 1, .opened, now: at(12))
        turns(hub, at: at(12))
        let second = events(factory.sockets[1])
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(events(factory.sockets[0]).count, 2)
        XCTAssertEqual(events(factory.sockets[0])[1], second[0])
        XCTAssertNotEqual(first[0], second[0], "the same wrap was transmitted again")
        // One relay accepts: the publish is done, for good.
        let wrap = try NostrEvent(json: String(second[0].dropFirst(#"["EVENT","#.count).dropLast()), maximumBytes: 70_000)
        let told = hub.socketEvent(line: 1, serial: 1, .text(Array(#"["OK","\#(wrap.id)",true,""]"#.utf8)), now: at(12.5))
        XCTAssertEqual(hub.waiting, 0)
        // The owner is told which transmission a relay has: evidence for "sent".
        XCTAssertTrue(told.contains { event in
            if case .published(let transmission) = event { return transmission.rumor.id == rumor.id }
            return false
        }, "the owner was not told that a relay accepted the publish")
        _ = hub.tick(now: at(20))
        turns(hub, at: at(20))
        _ = hub.tick(now: at(29))
        turns(hub, at: at(29))
        XCTAssertEqual(events(factory.sockets[0]).count, 2)
        XCTAssertEqual(events(factory.sockets[1]).count, 1)
    }

    private func rumor(_ number: Int64, from key: LinkSecretKey, to recipient: LinkPublicKey) throws -> NostrRumor {
        try LinkEnvelope(
            body: .chat("text \(number)"), sentAt: at(0), messageID: String(format: "%016llx", number), number: number, generation: 0,
            acknowledges: 0
        ).rumor(from: key.publicKey, to: recipient)
    }

    private func wrapID(_ frame: String) throws -> String {
        try NostrEvent(json: String(frame.dropFirst(#"["EVENT","#.count).dropLast()), maximumBytes: 70_000).id
    }

    private func ok(_ id: String, _ accepted: Bool = true) -> SocketEvent {
        .text(Array(#"["OK","\#(id)",\#(accepted),"\#(accepted ? "" : "blocked: no")"]"#.utf8))
    }

    /// A burst of publishes is wrapped one per turn, at most sixteen wait
    /// for a relay's answer, and they go out in the order they were asked.
    func testHubMakesOneWrapPerTurnAndKeepsAFewInFlight() throws {
        let factory = ScriptedFactory()
        let (hub, key) = hub(factory)
        var entropy = SystemEntropy()
        let recipient = LinkSecretKey.generate(entropy: &entropy).publicKey
        hub.start(now: at(0))
        _ = hub.socketEvent(line: 0, serial: 1, .opened, now: at(1))
        let rumors = try (1...40).map { try rumor(Int64($0), from: key, to: recipient) }
        for rumor in rumors { hub.transmit(Transmission(recipient: recipient, rumor: rumor, delivery: .durable), now: at(1)) }
        let socket = factory.sockets[0]
        XCTAssertEqual(events(socket).count, 0, "a burst was wrapped inside the calls that asked for it")
        XCTAssertTrue(hub.wantsTurn)
        for expected in 1...RelayHub.maximumInFlight {
            hub.turn(now: at(1))
            XCTAssertEqual(events(socket).count, expected, "a turn made more or less than one wrap")
        }
        XCTAssertFalse(hub.wantsTurn, "more than \(RelayHub.maximumInFlight) publishes may wait for an answer")
        hub.turn(now: at(1))
        XCTAssertEqual(events(socket).count, RelayHub.maximumInFlight)
        XCTAssertEqual(hub.inFlight, RelayHub.maximumInFlight)

        // Every answer frees a place; the rest follow in their order.
        var published: [String] = []
        var answered = 0
        while answered < 40 {
            let frames = events(socket)
            XCTAssertLessThan(answered, frames.count, "nothing left to answer and \(40 - answered) publishes never went out")
            guard answered < frames.count else { break }
            for event in hub.socketEvent(line: 0, serial: 1, ok(try wrapID(frames[answered])), now: at(2)) {
                if case .published(let transmission) = event { published.append(transmission.rumor.id) }
            }
            answered += 1
            XCTAssertLessThanOrEqual(hub.inFlight, RelayHub.maximumInFlight)
            if hub.wantsTurn { hub.turn(now: at(2)) }
            XCTAssertLessThanOrEqual(events(socket).count, answered + RelayHub.maximumInFlight)
        }
        XCTAssertEqual(published, rumors.map(\.id), "the publishes did not go out in the order they were asked")
        XCTAssertEqual(hub.waiting, 0)
        XCTAssertEqual(hub.counters.peakInFlight, RelayHub.maximumInFlight)
    }

    /// One relay accepts a publish: the other relay that was handed the
    /// same wrap is still expected to answer it, so a relay that stays
    /// silent while another accepts everything is found silent, and its
    /// connection is made again.
    func testRelayThatStaysSilentIsFoundAlsoWhenAnotherOneAccepts() throws {
        let factory = ScriptedFactory()
        let (hub, key) = hub(factory, relays: 2)
        var entropy = SystemEntropy()
        let recipient = LinkSecretKey.generate(entropy: &entropy).publicKey
        hub.start(now: at(0))
        _ = hub.socketEvent(line: 0, serial: 1, .opened, now: at(0))
        _ = hub.socketEvent(line: 1, serial: 1, .opened, now: at(0))
        // Both relays serve the subscription: a relay is not given up for that.
        for line in 0...1 { _ = hub.socketEvent(line: line, serial: 1, .text(Array(#"["EOSE","briglia"]"#.utf8)), now: at(0)) }
        for round in 0..<3 {
            let time = Double(round) * 11
            hub.transmit(Transmission(recipient: recipient, rumor: try rumor(Int64(round + 1), from: key, to: recipient), delivery: .durable), now: at(time))
            turns(hub, at: at(time))
            let frame = try XCTUnwrap(events(factory.sockets[0]).last)
            _ = hub.socketEvent(line: 0, serial: 1, ok(try wrapID(frame)), now: at(time + 0.5))
            XCTAssertEqual(hub.waiting, 0)
            XCTAssertEqual(hub.handedCount, 1, "the relay that has not answered is not expected to any more")
            XCTAssertFalse(factory.sockets[1].closed)
            _ = hub.tick(now: at(time + 10.5))
            XCTAssertEqual(hub.handedCount, 0)
        }
        XCTAssertTrue(factory.sockets[1].closed, "a relay that answered nothing three times kept its connection")
        XCTAssertFalse(factory.sockets[0].closed)
    }

    /// Withdrawing a recipient reaches what a relay was handed and has not
    /// answered, with or without a ticket: an ephemeral event, and the
    /// copy of a publish another relay accepted.
    func testWithdrawingARecipientReachesWhatRelaysWereHanded() throws {
        let factory = ScriptedFactory()
        let (hub, key) = hub(factory, relays: 2)
        var entropy = SystemEntropy()
        let recipient = LinkSecretKey.generate(entropy: &entropy).publicKey
        let other = LinkSecretKey.generate(entropy: &entropy).publicKey
        hub.start(now: at(0))
        _ = hub.socketEvent(line: 0, serial: 1, .opened, now: at(0))
        _ = hub.socketEvent(line: 1, serial: 1, .opened, now: at(0))
        hub.transmit(Transmission(recipient: recipient, rumor: try rumor(1, from: key, to: recipient), delivery: .ephemeral), now: at(0))
        hub.transmit(Transmission(recipient: other, rumor: try rumor(2, from: key, to: other), delivery: .ephemeral), now: at(0))
        hub.transmit(Transmission(recipient: recipient, rumor: try rumor(3, from: key, to: recipient), delivery: .durable), now: at(0))
        turns(hub, at: at(0))
        let frame = try XCTUnwrap(events(factory.sockets[0]).last)
        _ = hub.socketEvent(line: 0, serial: 1, ok(try wrapID(frame)), now: at(0.5))
        // Two ephemeral events at two relays each, and the accepted
        // publish's copy at the second relay.
        XCTAssertEqual(hub.handedCount, 5)
        hub.cancel(recipient: recipient)
        XCTAssertEqual(hub.handedCount, 2, "events for a withdrawn recipient are still expected at the relays")
        XCTAssertEqual(hub.counters.handedWithdrawn, 3)
    }

    /// Round 3, F2. Withdrawing a kind of transmission reaches the copy a
    /// relay still holds when the ticket is gone: one relay said OK (the
    /// publish is done, its ticket ends), the other answered
    /// `auth-required:` and its session keeps the wrap to transmit it once
    /// more when the authentication succeeds. After the withdrawal nothing
    /// is transmitted for it again; what was not withdrawn still is.
    func testWithdrawingAKindOfPublishReachesWhatARelayKeepsAfterAnotherSaidOK() throws {
        let factory = ScriptedFactory()
        let (hub, key) = hub(factory, relays: 2)
        var entropy = SystemEntropy()
        let recipient = LinkSecretKey.generate(entropy: &entropy).publicKey
        hub.start(now: at(0))
        _ = hub.socketEvent(line: 0, serial: 1, .opened, now: at(0))
        _ = hub.socketEvent(line: 1, serial: 1, .opened, now: at(0))
        // The second relay asks the phone to authenticate; the phone
        // answers, and the relay takes its time over it.
        _ = hub.socketEvent(line: 1, serial: 1, .text(Array(#"["AUTH","challenge-of-the-second-relay"]"#.utf8)), now: at(0))
        let answer = try XCTUnwrap(factory.sockets[1].sent.first { $0.hasPrefix(#"["AUTH""#) }, "the phone did not answer the request to authenticate")
        let authentication = try HandRelay.eventID(in: answer)

        hub.transmit(Transmission(recipient: recipient, rumor: try rumor(1, from: key, to: recipient), delivery: .durable), now: at(1))
        hub.transmit(Transmission(recipient: recipient, rumor: try rumor(2, from: key, to: recipient), delivery: .durable), now: at(1))
        turns(hub, at: at(1))
        let wraps = try events(factory.sockets[1]).map(wrapID)
        XCTAssertEqual(wraps.count, 2)
        XCTAssertEqual(try events(factory.sockets[0]).map(wrapID), wraps)
        // The first relay accepts both: the publishes are done, their
        // tickets are gone.
        for id in wraps { _ = hub.socketEvent(line: 0, serial: 1, ok(id), now: at(1.5)) }
        XCTAssertEqual(hub.waiting, 0)
        // The second relay wants the authentication first.
        for id in wraps {
            _ = hub.socketEvent(line: 1, serial: 1, .text(Array(#"["OK","\#(id)",false,"auth-required: authenticate first"]"#.utf8)), now: at(1.5))
        }
        XCTAssertEqual(hub.handedCount, 2, "the test's second relay does not hold the two wraps any more")
        XCTAssertEqual(events(factory.sockets[1]).count, 2)

        // Number 1 is withdrawn (the phone's session ended, or its chat is
        // being erased); number 2 is not.
        hub.withdraw { $0.rumor.tagValues("seq").first == "1" }
        XCTAssertEqual(hub.handedCount, 1, "a copy a relay kept after another relay's OK was not reached by the withdrawal")
        // Only now does the authentication succeed.
        _ = hub.socketEvent(line: 1, serial: 1, ok(authentication), now: at(2))
        let after = try events(factory.sockets[1]).map(wrapID)
        XCTAssertEqual(after.filter { $0 == wraps[0] }.count, 1, "a withdrawn text was transmitted again when the relay's authentication succeeded")
        XCTAssertEqual(after.filter { $0 == wraps[1] }.count, 2, "the test's premise: what was not withdrawn is transmitted again after authentication")
        XCTAssertTrue(events(factory.sockets[0]).count == 2)
    }

    /// The connection that carried a publish ends while another relay is
    /// up: the publish is made again after its delay, not at once.
    func testPublishWhoseConnectionEndedIsMadeAgainAfterItsDelay() throws {
        let factory = ScriptedFactory()
        let (hub, key) = hub(factory, relays: 2)
        var entropy = SystemEntropy()
        let recipient = LinkSecretKey.generate(entropy: &entropy).publicKey
        hub.start(now: at(0))
        _ = hub.socketEvent(line: 0, serial: 1, .opened, now: at(0))
        _ = hub.socketEvent(line: 1, serial: 1, .opened, now: at(0))
        hub.transmit(Transmission(recipient: recipient, rumor: try rumor(1, from: key, to: recipient), delivery: .durable), now: at(0))
        turns(hub, at: at(0))
        XCTAssertEqual(events(factory.sockets[1]).count, 1)
        // The second relay refuses it; the first one's connection ends.
        _ = hub.socketEvent(line: 1, serial: 1, ok(try wrapID(events(factory.sockets[1])[0]), false), now: at(1))
        _ = hub.socketEvent(line: 0, serial: 1, .closed, now: at(2))
        turns(hub, at: at(2))
        XCTAssertEqual(events(factory.sockets[1]).count, 1, "a publish was made again at once when its connection ended")
        _ = hub.tick(now: at(6.9))
        turns(hub, at: at(6.9))
        XCTAssertEqual(events(factory.sockets[1]).count, 1)
        _ = hub.tick(now: at(7))
        turns(hub, at: at(7))
        XCTAssertEqual(events(factory.sockets[1]).count, 2, "the publish was not made again when its delay was over")
    }

    /// The hub passes the owner's "go on" to every connection.
    func testHubTellsItsSocketsToReadOn() {
        let factory = ScriptedFactory()
        let (hub, _) = hub(factory, relays: 2)
        hub.start(now: at(0))
        hub.resumeReading()
        XCTAssertEqual(factory.sockets.map(\.resumes), [1, 1])
        hub.shut()
        hub.resumeReading()
        XCTAssertEqual(factory.sockets.map(\.resumes), [1, 1])
    }

    // MARK: Reading from the relays

    func testReadingStopsAtTheHighMarkAndGoesOnAtTheLowOne() {
        let gate = ReadingGate()
        for _ in 1..<ReadingGate.highWater { XCTAssertTrue(gate.arrived()) }
        XCTAssertFalse(gate.arrived(), "reading went on with \(ReadingGate.highWater) frames waiting")
        XCTAssertFalse(gate.arrived(), "a frame that came while reading was stopped started it again")
        XCTAssertEqual(gate.pauses, 1)
        // 65 wait. Taking them down to the low mark starts reading again, once.
        var resumed = 0
        var taken = 0
        while resumed == 0, taken < 200 {
            if gate.taken() { resumed += 1 }
            taken += 1
        }
        XCTAssertEqual(taken, ReadingGate.highWater + 1 - ReadingGate.lowWater, "reading went on before the low mark, or not at it")
        XCTAssertFalse(gate.taken())
        XCTAssertTrue(gate.arrived())
        XCTAssertEqual(gate.most, ReadingGate.highWater + 1)
    }

    /// A socket that was told "no more" reads on when told so, also when
    /// the "go on" comes before the socket has parked (the owner answers
    /// from another thread): it is never left parked for good.
    func testSocketReadsOnWhenToldAlsoWhenToldEarly() {
        var reading = ReadSwitch()
        reading.delivering()
        XCTAssertTrue(reading.delivered(more: true))
        XCTAssertFalse(reading.resume(), "a socket that is reading was told to read twice")
        // The stray "go on" above is not kept for a later frame.
        reading.delivering()
        XCTAssertFalse(reading.delivered(more: false))
        XCTAssertTrue(reading.resume())
        XCTAssertFalse(reading.resume())
        // "Go on" between the frame's delivery and its answer being looked at.
        reading.delivering()
        XCTAssertFalse(reading.resume())
        XCTAssertTrue(reading.delivered(more: false), "a socket parked although its owner had said go on")
        reading.delivering()
        XCTAssertFalse(reading.delivered(more: false))
    }

    private func events(_ socket: ScriptedFactory.Socket) -> [String] {
        socket.sent.filter { $0.hasPrefix(#"["EVENT""#) }
    }

    func testHubWithdrawsWhatWaitedForAKeyWhosePairingEnded() throws {
        let factory = ScriptedFactory()
        let (hub, key) = hub(factory)
        var entropy = SystemEntropy()
        let recipient = LinkSecretKey.generate(entropy: &entropy).publicKey
        let rumor = try LinkEnvelope(body: .chat("typed before forget"), sentAt: at(0), messageID: "0011223344556677", number: 1, generation: 0, acknowledges: 0)
            .rumor(from: key.publicKey, to: recipient)
        hub.start(now: at(0))
        hub.transmit(Transmission(recipient: recipient, rumor: rumor, delivery: .durable), now: at(0))
        hub.cancel(recipient: recipient)
        XCTAssertEqual(hub.waiting, 0)
        _ = hub.socketEvent(line: 0, serial: 1, .opened, now: at(1))
        turns(hub, at: at(1))
        _ = hub.tick(now: at(30))
        turns(hub, at: at(30))
        XCTAssertTrue(factory.sockets[0].sent.allSatisfy { !$0.hasPrefix(#"["EVENT""#) }, "a withdrawn text was published")
    }
}

/// The real slot factory and disk stores, with a private temporary
/// Application Support directory and a synthetic Keychain per test.
final class LinkSlotTests: XCTestCase {
    private var support: URL!
    private var accounts: [String: MemoryKeyStore] = [:]
    private var root: URL { support.appendingPathComponent("Link", isDirectory: true) }
    private var catalog: URL { root.appendingPathComponent("slots") }

    override func setUpWithError() throws {
        support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try DurableFile.prepareDirectory(support)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: support)
    }

    private func keys(_ account: String) -> MemoryKeyStore {
        if let keys = accounts[account] { return keys }
        let keys = MemoryKeyStore()
        accounts[account] = keys
        return keys
    }

    private var factory: LinkSlotFactory {
        LinkSlotFactory(support: support, keyStore: { self.keys($0) })
    }

    private func failing(write: Int, afterRename: Bool) -> LinkSlotFactory {
        var count = 0
        return LinkSlotFactory(support: support, keyStore: { self.keys($0) }) { bytes, url in
            count += 1
            if count == write {
                if afterRename {
                    try DurableFile.write(bytes, to: url, flushDirectory: { _ in throw TestFailure.injected })
                }
                throw TestFailure.injected
            }
            try DurableFile.write(bytes, to: url)
        }
    }

    private func key(_ byte: UInt8) throws -> LinkSecretKey {
        try LinkSecretKey(bytes: Array(repeating: byte, count: 32))
    }

    func testIndependentKeyChatVaultAndLedgerWithIdenticalRowIDs() throws {
        let first = try factory.reserve(for: key(1).publicKey)
        let second = try factory.reserve(for: key(2).publicKey)
        let slots: [LinkSlot] = [.legacy, first, second]
        XCTAssertEqual(try factory.reserve(for: key(1).publicKey), first)
        XCTAssertEqual(try factory.slots(), slots)
        XCTAssertEqual(Set(slots.map(\.account)).count, 3)
        XCTAssertEqual(LinkSlot.legacy.account, "slot-0.device-key")
        let scope = ChatScope(assistant: try key(1).publicKey.hex, device: "same-device", wipe: 0)
        for (index, slot) in slots.enumerated() {
            let stores = try factory.open(slot)
            try stores.keys.save(key(UInt8(index + 3)))
            try stores.chat.add(ChatRow(localID: "row", scope: scope, direction: .outgoing, number: nil, itemID: "item",
                                        role: "user", kind: .text, text: String(index), sentAt: 123, state: .draft, code: nil))
            try stores.vault.keep([UInt8(index)], scope: scope, id: "item")
            try stores.ledger.add(UploadRecord(itemID: "item", sha256: "same", host: "test.invalid",
                                               keyHex: String(repeating: "1", count: 64), at: Int64(index)))
        }
        let restarted = factory
        for (index, slot) in try restarted.slots().enumerated() {
            let stores = try restarted.open(slot)
            guard case .value(let stored) = stores.keys.load(),
                  case .value(let rows) = stores.chat.rows(of: scope.assistant) else { return XCTFail() }
            XCTAssertEqual(stored.publicKey, try key(UInt8(index + 3)).publicKey)
            XCTAssertEqual(rows.map(\.text), [String(index)])
            let file = try XCTUnwrap(stores.vault.url(scope: scope, id: "item"))
            XCTAssertEqual(try Data(contentsOf: file), Data([UInt8(index)]))
            XCTAssertEqual(try stores.ledger.records().map(\.at), [Int64(index)])
        }
        let a = try restarted.open(first)
        try a.vault.erase(assistant: scope.assistant, before: nil)
        try a.chat.erase(assistant: scope.assistant)
        try a.ledger.remove(sha256: "same", host: "test.invalid")
        for slot in slots {
            let stores = try factory.open(slot)
            guard case .value(let rows) = stores.chat.rows(of: scope.assistant) else { return XCTFail() }
            XCTAssertEqual(rows.isEmpty, slot == first)
            XCTAssertEqual(stores.vault.has(scope: scope, id: "item"), slot != first)
            XCTAssertEqual(try stores.ledger.records().isEmpty, slot == first)
        }
    }

    func testInterruptedRegistrationBeforeAndAfterBothRenamesIsRetryable() throws {
        let first = try factory.reserve(for: key(1).publicKey)
        var expected: [LinkSlot] = [.legacy, first]
        for write in [1, 2] {
            for afterRename in [false, true] {
                let assistant = try key(UInt8(expected.count)).publicKey
                let cut = failing(write: write, afterRename: afterRename)
                XCTAssertThrowsError(try cut.reserve(for: assistant))
                let slot = LinkSlot.additional(assistant)
                if write == 1 && !afterRename {
                    XCTAssertEqual(try factory.slots(), expected)
                    XCTAssertThrowsError(try factory.open(slot))
                } else {
                    XCTAssertEqual(try factory.slots(), expected + [slot])
                }
                XCTAssertEqual(try factory.reserve(for: assistant), slot)
                expected.append(slot)
                XCTAssertEqual(try factory.slots(), expected)
                XCTAssertEqual(try factory.open(slot).slot, slot)
                XCTAssertEqual(keys(slot.account).saves, 0)
            }
        }
    }

    func testLostStaleOrDamagedCatalogNeverForgetsAdditionalLinks() throws {
        let legacy = try factory.openLegacy()
        XCTAssertTrue(legacy.catalogAvailable)
        let stale = try Data(contentsOf: catalog)
        let slot = try factory.reserve(for: key(1).publicKey)
        let saved = try Data(contentsOf: catalog)
        let next = try key(2).publicKey
        for damage in [Data(), Data(saved.dropLast()), stale, Data("briglia-slots-v2".utf8)] {
            try damage.write(to: catalog)
            XCTAssertFalse(try factory.openLegacy().catalogAvailable)
            XCTAssertThrowsError(try factory.slots())
            XCTAssertThrowsError(try factory.reserve(for: next))
            XCTAssertThrowsError(try factory.open(slot))
            XCTAssertEqual(try Data(contentsOf: catalog), damage)
        }
        try FileManager.default.removeItem(at: catalog)
        XCTAssertFalse(try factory.openLegacy().catalogAvailable)
        XCTAssertThrowsError(try factory.slots())
        XCTAssertFalse(FileManager.default.fileExists(atPath: catalog.path))
        try FileManager.default.createDirectory(at: catalog, withIntermediateDirectories: false)
        XCTAssertFalse(try factory.openLegacy().catalogAvailable)
        XCTAssertThrowsError(try factory.reserve(for: next))
        try FileManager.default.removeItem(at: catalog)
        try saved.write(to: catalog)
        XCTAssertEqual(try factory.slots(), [.legacy, slot])
        XCTAssertEqual(try factory.open(slot).slot, slot)
    }

    /// The app was deleted and installed again: its keys are still there,
    /// its files are not.
    func testAKeyLeftBehindByADeletedAppDoesNotStopAConnection() throws {
        let slot = try factory.reserve(for: key(1).publicKey)
        for account in [slot.account, LinkSlot.legacy.account] { try keys(account).save(key(3)) }
        try FileManager.default.removeItem(at: support)
        try DurableFile.prepareDirectory(support)
        XCTAssertEqual(try factory.slots(), [.legacy])
        // Locked, or it can't be deleted just now: tried again later.
        keys(slot.account).setUnreadable(true)
        XCTAssertThrowsError(try factory.reserve(for: key(1).publicKey))
        keys(slot.account).setUnreadable(false)
        keys(slot.account).setFailing(true)
        XCTAssertThrowsError(try factory.reserve(for: key(1).publicKey))
        XCTAssertEqual(try factory.slots(), [.legacy])
        keys(slot.account).setFailing(false)
        XCTAssertEqual(try factory.reserve(for: key(1).publicKey), slot)
        XCTAssertNil(keys(slot.account).current)
        XCTAssertEqual(try factory.slots(), [.legacy, slot])
        XCTAssertEqual(try factory.open(slot).slot, slot)
        XCTAssertNotNil(keys(LinkSlot.legacy.account).current, "the first place replaces its key when it is paired")
    }

    /// A list that can't be read may well know the place of that key.
    func testAKeyIsNeverRemovedWhileTheListOrAFolderMayKnowIt() throws {
        let slot = try factory.reserve(for: key(1).publicKey)
        try keys(slot.account).save(key(3))
        let saved = try Data(contentsOf: catalog)
        try Data(saved.dropLast()).write(to: catalog)
        XCTAssertThrowsError(try factory.reserve(for: key(1).publicKey))
        try FileManager.default.removeItem(at: catalog)
        XCTAssertThrowsError(try factory.reserve(for: key(1).publicKey), "its folder is there")
        XCTAssertEqual(keys(slot.account).current?.publicKey, try key(3).publicKey)
        try saved.write(to: catalog)
        XCTAssertEqual(try factory.reserve(for: key(1).publicKey), slot)
        XCTAssertEqual(keys(slot.account).current?.publicKey, try key(3).publicKey)
    }

    func testRefusesOccupiedAccountAndDamagedOrAliasedSlot() throws {
        let slot = LinkSlot.additional(try key(1).publicKey)
        let folder = root.appendingPathComponent(slot.id, isDirectory: true)
        let legacy = root.appendingPathComponent("slot-0", isDirectory: true)
        let assistant = try XCTUnwrap(slot.assistant)
        XCTAssertThrowsError(try factory.open(slot))
        keys(slot.account).setUnreadable(true)
        XCTAssertThrowsError(try factory.reserve(for: assistant))
        XCTAssertEqual(try factory.slots(), [.legacy])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        accounts[slot.account] = MemoryKeyStore()
        XCTAssertEqual(try factory.reserve(for: assistant), slot)
        let moved = root.appendingPathComponent("saved", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: moved)
        XCTAssertThrowsError(try factory.open(slot))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: legacy)
        XCTAssertThrowsError(try factory.open(slot))
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: moved, to: folder)
        let link = folder.appendingPathComponent("app-link.json")
        let bytes = try Data(contentsOf: link)
        try Data([0]).write(to: link)
        XCTAssertThrowsError(try factory.open(slot))
        XCTAssertEqual(try Data(contentsOf: link), Data([0]))
        try FileManager.default.removeItem(at: link)
        XCTAssertThrowsError(try factory.open(slot))
        XCTAssertThrowsError(try factory.reserve(for: assistant))
        XCTAssertFalse(FileManager.default.fileExists(atPath: link.path))
        try bytes.write(to: link)
        XCTAssertEqual(try factory.open(slot).slot, slot)
        XCTAssertEqual(keys(slot.account).saves, 0)
    }

    /// What can't be read in the first place says nothing about the others.
    func testDamagedFirstPlaceLeavesTheOtherChatsOpen() throws {
        let slot = try factory.reserve(for: key(1).publicKey)
        let folder = root.appendingPathComponent("slot-0", isDirectory: true)
        let link = folder.appendingPathComponent("app-link.json")
        try Data([0]).write(to: link)
        XCTAssertEqual(try factory.open(slot).slot, slot)
        XCTAssertThrowsError(try factory.reserve(for: key(2).publicKey), "It could be this one's")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createDirectory(at: link, withIntermediateDirectories: false)
        XCTAssertEqual(try factory.open(slot).slot, slot)
        XCTAssertThrowsError(try factory.reserve(for: key(2).publicKey))
        XCTAssertEqual(try factory.slots(), [.legacy, slot])

        XCTAssertThrowsError(try failing(key: "slot-0.device-key").forget(.legacy))
        try factory.forget(.legacy)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertEqual(try factory.slots(), [.legacy, slot])
        XCTAssertEqual(try factory.openLegacy().slot, .legacy)
        XCTAssertEqual(try factory.open(slot).slot, slot)
        XCTAssertEqual(try factory.reserve(for: key(2).publicKey), try LinkSlot.additional(key(2).publicKey))
    }

    private func failing(key account: String) -> LinkSlotFactory {
        LinkSlotFactory(support: support, keyStore: {
            guard $0 == account else { return self.keys($0) }
            let broken = MemoryKeyStore()
            broken.setFailing(true)
            return broken
        })
    }

    /// Given up by the user, whatever is wrong with it, and also after an
    /// interruption. Its assistant can then be connected like a new one.
    func testForgettingAnUnreadableSlotEmptiesItsPlaceOnly() throws {
        let first = try factory.reserve(for: key(1).publicKey)
        let other = try factory.reserve(for: key(2).publicKey)
        let folder = root.appendingPathComponent(first.id, isDirectory: true)
        for damage in 0..<4 {
            try keys(first.account).save(key(3))
            switch damage {
            case 0: try Data([0]).write(to: folder.appendingPathComponent("app-link.json"))
            case 1: try FileManager.default.removeItem(at: folder.appendingPathComponent("chat.sqlite"))
            case 2: try FileManager.default.removeItem(at: folder)
            default: keys(first.account).setUnreadable(true)
            }
            XCTAssertThrowsError(try factory.open(first))
            // Cut short before the list was written: nothing opens, and the
            // same can be done again.
            XCTAssertThrowsError(try failing(write: 1, afterRename: false).forget(first))
            XCTAssertEqual(Set(try factory.slots()), [.legacy, first, other])
            XCTAssertThrowsError(try factory.open(first))
            XCTAssertThrowsError(try factory.reserve(for: key(1).publicKey))
            try factory.forget(first)
            XCTAssertEqual(try factory.slots(), [.legacy, other])
            XCTAssertThrowsError(try factory.forget(first))
            XCTAssertEqual(try factory.open(other).slot, other)
            XCTAssertNil(keys(first.account).current)
            XCTAssertEqual(try factory.reserve(for: key(1).publicKey), first)
            XCTAssertEqual(try factory.open(first).slot, first)
        }
    }

    func testSwappedDatabasesAndVaultsCannotBeAdopted() throws {
        let a = try factory.reserve(for: key(1).publicKey)
        let b = try factory.reserve(for: key(2).publicKey)
        let manager = FileManager.default
        let temp = root.appendingPathComponent("swap")
        for component in ["chat.sqlite", "files"] {
            let first = root.appendingPathComponent(a.id).appendingPathComponent(component)
            let second = root.appendingPathComponent(b.id).appendingPathComponent(component)
            func swap() throws {
                try manager.moveItem(at: first, to: temp)
                try manager.moveItem(at: second, to: first)
                try manager.moveItem(at: temp, to: second)
            }
            try swap()
            XCTAssertThrowsError(try factory.open(a))
            XCTAssertThrowsError(try factory.open(b))
            XCTAssertEqual(try factory.openLegacy().slot, .legacy)
            try swap()
            XCTAssertEqual(try factory.open(a).slot, a)
            XCTAssertEqual(try factory.open(b).slot, b)
        }
    }

    func testInvalidButChecksummedCatalogCannotSupplyPathsOrDuplicateAnIdentity() throws {
        let assistant = try key(1).publicKey
        let slot = try factory.reserve(for: assistant)
        let valid = try Data(contentsOf: catalog)
        for suffix in [assistant.hex, "../slot-0", "slot-0", "+" + assistant.hex, assistant.hex.uppercased()] {
            let body = Array("briglia-slots-v1\nslot-0\n\(assistant.hex)\n\(suffix)\n".utf8)
            let bad = Data(body + Array(BlobCipher.sha256Hex(body).utf8))
            try bad.write(to: catalog)
            XCTAssertThrowsError(try factory.slots())
            XCTAssertFalse(try factory.openLegacy().catalogAvailable)
            XCTAssertEqual(try Data(contentsOf: catalog), bad)
        }
        try valid.write(to: catalog)
        XCTAssertEqual(try factory.slots(), [.legacy, slot])
    }

    func testPreCatalogPairingAndPendingSendSurviveFailedMigrationAndRestart() async throws {
        var check = Checks()
        let world = TestWorld(clock: ManualClock())
        let directory = root.appendingPathComponent("slot-0", isDirectory: true)
        try DurableFile.prepareDirectory(directory)
        let vault = DiskFileVault(directory: support.appendingPathComponent("files", isDirectory: true))
        let ledger = DiskUploadLedger(url: vault.directory.appendingPathComponent("uploads.json"))
        var config = PhoneHost.Configuration()
        config.runsTicker = false
        config.files.vault = vault
        config.files.ledger = ledger
        let device = keys("slot-0.device-key")
        let original = PhoneHost(keys: device, storage: FileLinkStorage(directory: directory),
                                 chat: SQLiteChatStore(url: directory.appendingPathComponent("chat.sqlite")),
                                 factory: world.factory, clock: world.clock, configuration: config, report: { _ in })
        await original.start()
        let publicKey = try await original.pair(payload: world.offer())
        await check.eventually("first session") { await original.snapshot().reconciled }
        let snapshot = await original.snapshot()
        let scope = try XCTUnwrap(snapshot.scope)
        world.setOffline(true)
        world.dropConnections()
        await check.eventually("offline") { await original.snapshot().relaysUp == 0 }
        try await original.say("waiting for the original assistant")
        let pending = await original.currentRows()
        check.equal(pending.map(\.state), [.queued])
        await original.stop()
        try vault.keep([1, 2, 3], scope: scope, id: "original")
        let record = UploadRecord(itemID: "original", sha256: "test", host: "test.invalid",
                                  keyHex: String(repeating: "1", count: 64), at: world.clock.now().milliseconds)
        try ledger.add(record)
        let document = directory.appendingPathComponent("app-link.json")
        let before = try Data(contentsOf: document)
        let abandoned = root.appendingPathComponent(".slots.interrupted.tmp")
        try Data([0]).write(to: abandoned)
        for afterRename in [false, true] {
            let stores = try failing(write: 1, afterRename: afterRename).openLegacy()
            check.isFalse(stores.catalogAvailable)
            check.equal(stores.slot, .legacy)
            check.equal(try Data(contentsOf: document), before)
            check.isFalse(FileManager.default.fileExists(atPath: abandoned.path))
            check.equal(stores.vault.directory.path, vault.directory.path)
            check.equal(stores.ledger.url.path, ledger.url.path)
            check.equal(try stores.ledger.records(), [record])
            let url = try XCTUnwrap(stores.vault.url(scope: scope, id: "original"))
            check.equal(try Data(contentsOf: url), Data([1, 2, 3]))
            let host = stores.host(configuration: config, factory: world.factory, clock: world.clock, report: { _ in })
            await host.start()
            let restored = await host.snapshot()
            check.equal(restored.scope, scope)
            check.equal(restored.phase, .paired)
            check.equal(restored.device, publicKey)
            check.equal(restored.unanswered, 1)
            let rows = await host.currentRows()
            check.equal(rows.map(\.itemID), pending.map(\.itemID))
            check.equal(rows.map(\.state), [.queued])
            await host.stop()
        }
        let reopened = try factory.openLegacy()
        check.isTrue(reopened.catalogAvailable)
        check.equal(try factory.slots(), [.legacy])
        check.equal(try Data(contentsOf: document), before)
        do {
            _ = try factory.reserve(for: LinkPublicKey(hex: scope.assistant))
            check.require(false, "allocated the assistant already paired in slot zero")
        } catch LinkSlotFactory.Failure.legacyAssistant {}
        world.setOffline(false)
        let host = reopened.host(configuration: config, factory: world.factory, clock: world.clock, report: { _ in })
        await host.start()
        await check.eventually("the original item was acknowledged") { await host.snapshot().unanswered == 0 }
        check.equal(world.texts, ["waiting for the original assistant"])
        check.equal(world.textIDs, pending.map(\.itemID))
        check.equal(device.saves, 1)
        await host.stop()
        try check.done()
    }

    /// The tables of a chat database, after `changes` to it.
    private func tables(_ database: URL, after changes: String = "") throws -> Set<String> {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(database.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_exec(handle, changes, nil, nil, nil) == SQLITE_OK else { throw TestFailure.injected }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(handle, "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'",
                                 -1, &statement, nil) == SQLITE_OK else { throw TestFailure.injected }
        var names: Set<String> = []
        while sqlite3_step(statement) == SQLITE_ROW { names.insert(String(cString: sqlite3_column_text(statement, 0))) }
        return names
    }

    /// The data folder as build 7 leaves it: its one link in `slot-0`, no
    /// list of slots, and a chat database without the two tables added
    /// since. The ordinary start opens it, where it is, again and again.
    func testBuildSevenDataFolderOpensWithItsChatKeyAndPairing() async throws {
        var check = Checks()
        let world = TestWorld(clock: ManualClock())
        let directory = root.appendingPathComponent("slot-0", isDirectory: true)
        try DurableFile.prepareDirectory(directory)
        let database = directory.appendingPathComponent("chat.sqlite")
        let device = keys("slot-0.device-key")
        var config = PhoneHost.Configuration()
        config.runsTicker = false
        let original = PhoneHost(keys: device, storage: FileLinkStorage(directory: directory), chat: SQLiteChatStore(url: database),
                                 factory: world.factory, clock: world.clock, configuration: config, report: { _ in })
        await original.start()
        let publicKey = try await original.pair(payload: world.offer())
        await check.eventually("first session") { await original.snapshot().reconciled }
        try world.act { _, assistant, now in try assistant.post("before the update", now: now) }
        await check.eventually("the chat") { await original.currentRows().count == 1 }
        let scope = await original.snapshot().scope
        await original.stop()
        let added: Set = ["assistant_operations", "assistant_binding"]
        // Build 7 too keeps `update_import` until the first update request.
        let old: Set = ["rows", "chats", "duties", "purges", "update_requests", "update_import"]
        check.equal(try tables(database, after: added.map { "DROP TABLE \($0);" }.joined()), old)
        check.isFalse(FileManager.default.fileExists(atPath: catalog.path))
        let document = directory.appendingPathComponent("app-link.json")
        let before = try Data(contentsOf: document)

        config.assistantDiscovery = true
        for start in 1...2 {
            let stores = try factory.openLegacy()
            check.isTrue(stores.catalogAvailable)
            check.equal(try factory.slots(), [.legacy])
            if start == 1 { check.equal(try Data(contentsOf: document), before) }
            let host = stores.host(configuration: config, factory: world.factory, clock: world.clock, report: { _ in })
            await host.start()
            let opened = await host.snapshot()
            check.equal(opened.phase, .paired)
            check.equal(opened.scope, scope)
            check.equal(opened.device, publicKey)
            let texts = ["before the update", "after the update"]
            let rows = await host.currentRows()
            check.equal(rows.map(\.text), Array(texts.prefix(start)))
            // Opening takes the rows of `update_import` over and drops it.
            check.equal(try tables(database), old.subtracting(["update_import"]).union(added))
            if start == 1 {
                try world.act { _, assistant, now in try assistant.post(texts[1], now: now) }
                await check.eventually("the same pairing goes on") { await host.currentRows().map(\.text) == texts }
            }
            await host.stop()
            world.clock.advance(seconds: 2)
        }
        check.equal(device.saves, 1)
        try check.done()
    }

    func testSameNameDifferentPeersAndWrongOfferBeforeKeySave() async throws {
        var check = Checks()
        let first = TestWorld(clock: ManualClock())
        let second = TestWorld(clock: ManualClock())
        let one = try first.offer()
        let two = try second.offer()
        let a = try PairingOffer(payload: one)
        let b = try PairingOffer(payload: two)
        check.equal(a.name, b.name)
        let slotA = try factory.reserve(for: a.assistant)
        let slotB = try factory.reserve(for: b.assistant)
        check.notEqual(slotA, slotB)
        var config = PhoneHost.Configuration()
        config.runsTicker = false
        let hostA = try factory.open(slotA).host(configuration: config, factory: first.factory, clock: first.clock, report: { _ in })
        let hostB = try factory.open(slotB).host(configuration: config, factory: second.factory, clock: second.clock, report: { _ in })
        await hostA.start()
        await hostB.start()
        do {
            try await hostB.pair(payload: one)
            check.require(false, "accepted the other assistant's offer")
        } catch PhoneHost.Refusal.code {}
        check.equal(keys(slotB.account).saves, 0)
        check.equal(second.everOpened, 0)
        let deviceA = try await hostA.pair(payload: one)
        let deviceB = try await hostB.pair(payload: two)
        check.notEqual(deviceA, deviceB)
        await check.eventually("first paired") { await hostA.snapshot().reconciled }
        await check.eventually("second paired") { await hostB.snapshot().reconciled }
        try await hostA.say("first", localID: "same")
        try await hostB.say("second", localID: "same")
        await check.eventually("first acknowledged") { await hostA.snapshot().unanswered == 0 }
        await check.eventually("second acknowledged") { await hostB.snapshot().unanswered == 0 }
        check.equal(first.texts, ["first"])
        check.equal(second.texts, ["second"])
        await hostA.stop()
        await hostB.stop()
        for (slot, world, device, text) in [(slotA, first, deviceA, "first"), (slotB, second, deviceB, "second")] {
            world.setOffline(true)
            let host = try factory.open(slot).host(configuration: config, factory: world.factory, clock: world.clock, report: { _ in })
            await host.start()
            let snapshot = await host.snapshot()
            check.equal(snapshot.phase, .paired)
            check.equal(snapshot.assistant, slot.assistant?.hex)
            check.equal(snapshot.device, device)
            let rows = await host.currentRows()
            check.equal(rows.filter { $0.direction == .outgoing }.map(\.text), [text])
            await host.stop()
        }
        keys(slotB.account).setUnreadable(true)
        do {
            _ = try factory.open(slotB)
            check.require(false, "opened an unreadable key")
        } catch LinkSlotFactory.Failure.unavailable {}
        check.equal(try factory.open(slotA).slot, slotA)
        keys(slotB.account).setUnreadable(false)
        check.equal(try factory.open(slotB).slot, slotB)
        check.equal(keys(slotB.account).saves, 1)
        let original = keys(slotB.account)
        for wrong in [MemoryKeyStore(), keys(slotA.account)] {
            accounts[slotB.account] = wrong
            do {
                _ = try factory.open(slotB)
                check.require(false, "resumed a pairing without its own device key")
            } catch LinkSlotFactory.Failure.unavailable {}
        }
        accounts[slotB.account] = original
        check.equal(try factory.open(slotB).slot, slotB)
        try check.done()
    }
}
