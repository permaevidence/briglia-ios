import BrigliaLink
import XCTest

/// Checks of correction round 3 that need something the round added to
/// the link layer: the composer in `ChatFront` (F3), a directory flush
/// that can be made to fail (F4), the hub's knowledge that reading is
/// stopped (a note). They cannot be compiled against the layer as it was
/// at `2b93cae`; for them the planted bug that puts the old logic back is
/// the evidence that they check something (`tools/break-test.py`).
final class RoundThreeSeamTests: XCTestCase {
    private var world: TestWorld!
    private var phone: TestPhone!
    private var directory: URL!

    override func setUp() async throws {
        world = TestWorld(clock: ManualClock())
        phone = TestPhone(world: world)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-seam-\(UUID().uuidString)", isDirectory: true)
        try? DurableFile.prepareDirectory(directory)
    }

    override func tearDown() async throws {
        world.clock.release()
        await phone.host.stop()
        phone = nil
        world = nil
        try? FileManager.default.removeItem(at: directory)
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

    private func done(_ front: ChatFront) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            front.onHost { _ in continuation.resume() }
        }
    }

    private func wiped(from before: ChatScope) async {
        await until("the wipe was applied and the chat erased") {
            await self.phone.pass(seconds: 1)
            let snapshot = await self.phone.snapshot
            return snapshot.scope != nil && snapshot.scope != before && !snapshot.mustErase
        }
    }

    // MARK: F3, the composer

    /// What is in the composer and was not sent (a text being typed, a
    /// voice note being recorded) belongs to the chat it was begun in. A
    /// wipe on the computer empties it: it is not shown, not in memory,
    /// and "Send" sends nothing. The composer of the chat after the wipe
    /// works as any other.
    func testWhatIsInTheComposerGoesWithItsChat() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        hop.run()
        let before = try XCTUnwrap(front.scope)
        front.compose("typed and not sent")
        front.record(true)
        XCTAssertEqual(front.draft, "typed and not sent")
        XCTAssertTrue(front.isRecording)
        XCTAssertEqual(front.keptComposing?.scope, before, "what is typed does not carry the chat it is typed in")

        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        await wiped(from: before)
        hop.run()
        XCTAssertNotEqual(front.scope, before)
        XCTAssertEqual(front.draft, "", "a text typed before the wipe is still in the composer after it")
        XCTAssertFalse(front.isRecording, "a recording begun before the wipe goes on after it")
        XCTAssertNil(front.keptComposing, "what was in the composer before the wipe is still in memory after it")
        XCTAssertNil(front.sendDraft(), "\"Send\" sent something after the wipe emptied the composer")
        XCTAssertFalse(front.finishRecording())
        await done(front)
        await phone.pass(seconds: 6)
        await never("a text typed before the wipe was sent after it") { !self.world.texts.isEmpty }
        let rows = await phone.rows
        XCTAssertTrue(rows.isEmpty)

        await pairedAndReconciled()
        hop.run()
        front.compose("typed after the wipe")
        XCTAssertEqual(front.draft, "typed after the wipe")
        XCTAssertNotNil(front.sendDraft())
        XCTAssertEqual(front.draft, "", "the composer still holds a text that was sent")
        XCTAssertNil(front.keptComposing)
        await done(front)
        await until("the assistant took the text") { self.world.texts == ["typed after the wipe"] }
    }

    /// The wipe has reached the host and not yet the interface when the
    /// user presses "Send": the text leaves the composer with the chat it
    /// was typed in, the host refuses it for the chat of that moment, and
    /// the answer finds another chat on the screen. The text is not sent,
    /// not shown and not kept. (It is never given the chat after the wipe.)
    func testDraftIsSentIntoTheChatItWasTypedInOrNotAtAll() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        hop.run()
        let before = try XCTUnwrap(front.scope)
        front.compose("typed before the wipe")
        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        await wiped(from: before)
        await pairedAndReconciled()
        XCTAssertEqual(front.scope, before, "the test's interface has heard of the wipe already")
        XCTAssertNotNil(front.sendDraft())
        XCTAssertEqual(front.draft, "")
        await done(front)
        hop.run()
        XCTAssertNotEqual(front.scope, before)
        XCTAssertEqual(front.heldCount, 0, "a text typed before the wipe is kept after it")
        XCTAssertTrue(front.extras.isEmpty)
        XCTAssertNil(front.keptComposing)
        await phone.pass(seconds: 6)
        await never("a text typed before the wipe was sent after it") { !self.world.texts.isEmpty }
        let rows = await phone.rows
        XCTAssertTrue(rows.isEmpty, "a text typed before the wipe is a row of the chat after it")
    }

    /// While the host does not know which chat there is (its storage
    /// cannot be read), what is typed is typed in the chat it last knew:
    /// it stays in the composer, "Send" holds it as not sent for that
    /// chat, and it is shown there when the host knows again.
    func testComposerWhileTheHostDoesNotKnowItsChat() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await pair()
        hop.run()
        let known = try XCTUnwrap(front.scope)
        front.compose("begun before")
        await phone.host.background()
        phone.disk.failNextSaves(1, thenUnreadable: true)
        await phone.host.foreground()
        hop.run()
        XCTAssertTrue(front.snapshot.indeterminate, "the test did not make the storage unreadable")
        XCTAssertEqual(front.place, known)
        XCTAssertEqual(front.draft, "begun before", "what was being typed went when the storage merely could not be read")
        front.compose("begun before, finished blind")
        XCTAssertEqual(front.keptComposing?.scope, known)
        XCTAssertNotNil(front.sendDraft(), "a text typed while the storage could not be read was dropped")
        XCTAssertEqual(front.draft, "")
        XCTAssertEqual(front.heldCount, 1)

        phone.disk.setUnreadable(false)
        await phone.pass(seconds: 6)
        await pairedAndReconciled()
        hop.run()
        XCTAssertEqual(front.extras.map(\.text), ["begun before, finished blind"])
        await phone.pass(seconds: 6)
        await never("a text was sent by itself") { !self.world.texts.isEmpty }
    }

    // MARK: F4, a cleanup whose directory flush failed

    /// The copies an interrupted write left are removed and the directory's
    /// flush fails. The retry finds nothing left to remove: it is not done
    /// before the directory was flushed all the same.
    func testCleanupThatFailedAtItsFlushIsNotDoneUntilAFlushSucceeds() throws {
        let url = directory.appendingPathComponent("app-link.json")
        try DurableFile.write(Array("the document".utf8), to: url)
        let copy = directory.appendingPathComponent(DurableFile.temporaryPrefix(of: url) + UUID().uuidString + DurableFile.temporarySuffix)
        try Data("a complete copy, with a queued text".utf8).write(to: copy)
        var flushes = 0
        XCTAssertThrowsError(try DurableFile.removeAbandoned(beside: url) { _ in
            flushes += 1
            throw TestFailure.injected
        }, "a cleanup whose directory flush failed reported that it was done")
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "the test's failure came before the removal, not after it")
        XCTAssertEqual(flushes, 1)
        // Nothing is left to remove.
        try DurableFile.removeAbandoned(beside: url) { directory in
            flushes += 1
            try DurableFile.flushDirectory(directory)
        }
        XCTAssertEqual(flushes, 2, "a retry that found nothing left to remove did not flush the directory")
        // A retry whose flush fails again is not done either.
        XCTAssertThrowsError(try DurableFile.removeAbandoned(beside: url) { _ in throw TestFailure.injected })
        // A directory that is not there has nothing to flush.
        try DurableFile.removeAbandoned(beside: directory.appendingPathComponent("missing/app-link.json")) { _ in throw TestFailure.injected }
    }

    /// A directory flush the test can make fail, and counts.
    private final class FlushFault: @unchecked Sendable {
        private let lock = NSLock()
        private var failing = 0
        private var done = 0
        private var asked = 0

        func failNext(_ count: Int) { lock.lock(); failing = count; lock.unlock() }
        var succeeded: Int { lock.lock(); defer { lock.unlock() }; return done }
        var calls: Int { lock.lock(); defer { lock.unlock() }; return asked }

        func flush(_ directory: URL) throws {
            lock.lock()
            asked += 1
            let fail = failing > 0
            if fail { failing -= 1 }
            lock.unlock()
            if fail { throw TestFailure.injected }
            try DurableFile.flushDirectory(directory)
            lock.lock()
            done += 1
            lock.unlock()
        }
    }

    /// The same through the host, with real files: a start removes the
    /// copy an interrupted write left, and the directory's flush fails.
    /// The sweep stays owed, and the host's retry (which finds no copy)
    /// is done only when a flush has succeeded.
    func testSweepThatFailedAtItsFlushIsOwedUntilAFlushSucceeds() async throws {
        let fault = FlushFault()
        phone = TestPhone(world: world) { directory in FileLinkStorage(directory: directory, flush: { try fault.flush($0) }) }
        try await pair()
        await offline()
        try await phone.host.say("a queued secret")
        let file = phone.directory.appendingPathComponent(LinkFile.app.rawValue)
        let copy = phone.directory.appendingPathComponent(DurableFile.temporaryPrefix(of: file) + UUID().uuidString + DurableFile.temporarySuffix)
        try Data(contentsOf: file).write(to: copy)
        XCTAssertNotNil(try Data(contentsOf: copy).range(of: Data("a queued secret".utf8)), "the test's copy does not hold the text")

        fault.failNext(1)
        let before = fault.succeeded
        await phone.restart()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "the test's failure came before the removal, not after it")
        XCTAssertEqual(fault.succeeded, before, "the test's flush did not fail")
        XCTAssertTrue(
            phone.recorder.problems.contains { $0.contains("interrupted write") }, "a sweep whose flush failed was not reported: \(phone.recorder.problems)")
        await phone.pass(seconds: 1)
        XCTAssertEqual(fault.succeeded, before + 1, "the sweep was taken for done although the directory was never flushed after the removal")
        let settled = fault.calls
        await phone.pass(seconds: 1)
        await phone.pass(seconds: 1)
        XCTAssertEqual(fault.calls, settled, "a sweep that is done is done again")
        let rows = await phone.rows
        XCTAssertEqual(rows.map(\.state), [.queued])
    }

    // MARK: A note: a subscription is not judged while reading is stopped

    private func at(_ seconds: Double) -> LinkTime {
        LinkTime(milliseconds: 1_800_000_000_000 + Int64(seconds * 1000))
    }

    private func makeHub(_ factory: ScriptedFactory, relays: Int) -> RelayHub {
        var entropy = SystemEntropy()
        let key = LinkSecretKey.generate(entropy: &entropy)
        let addresses = (0..<relays).compactMap { RelayAddress("ws://127.0.0.1:\(7000 + $0)") }
        return RelayHub(addresses: addresses, identity: key, factory: factory, jitter: { 1 }, sink: { _, _, _ in true })
    }

    /// Two relays; reading from them is stopped for a long time (the
    /// owner is slow taking what one of them sent). What the other one
    /// delivered, its "that was everything stored" included, is in its
    /// socket, unread: neither is given up for a subscription that looks
    /// silent. When reading goes on, each has a whole timeout again; then
    /// the one that still serves nothing is given up, and the one whose
    /// "that was everything" was read is kept.
    func testSubscriptionIsNotJudgedWhileReadingIsStopped() {
        let factory = ScriptedFactory()
        let hub = makeHub(factory, relays: 2)
        hub.start(now: at(0))
        _ = hub.socketEvent(line: 0, serial: 1, .opened, now: at(0))
        _ = hub.socketEvent(line: 1, serial: 1, .opened, now: at(0))
        for time in [31.0, 62, 93] {
            _ = hub.tick(now: at(time), readingPaused: true)
            XCTAssertEqual(factory.sockets.map(\.closed), [false, false], "a relay was given up at \(time) s while its frames could not be read")
            // (Pings are answered: that a connection lives is always passed on.)
            for line in 0...1 { _ = hub.socketEvent(line: line, serial: 1, .pong, now: at(time)) }
        }
        // Reading goes on at 93 s. A whole timeout from the last look.
        _ = hub.tick(now: at(122), readingPaused: false)
        XCTAssertEqual(factory.sockets.map(\.closed), [false, false], "a relay was given up before it had a whole timeout after reading went on")
        _ = hub.socketEvent(line: 1, serial: 1, .text(Array(#"["EOSE","briglia"]"#.utf8)), now: at(122))
        _ = hub.tick(now: at(124), readingPaused: false)
        XCTAssertTrue(factory.sockets[0].closed, "a relay that never served its subscription was kept after reading went on")
        XCTAssertFalse(factory.sockets[1].closed)

        // The control: with reading going on, the same silence ends the
        // connection at the first look.
        let other = ScriptedFactory()
        let plain = makeHub(other, relays: 1)
        plain.start(now: at(0))
        _ = plain.socketEvent(line: 0, serial: 1, .opened, now: at(0))
        _ = plain.tick(now: at(31), readingPaused: false)
        XCTAssertTrue(other.sockets[0].closed, "the test's control: a silent subscription is not given up at all")
    }
}
