import BrigliaLink
import XCTest

/// Codex's review of the app's third slice, round 1 (2026-11-26, at
/// `6e3af00`): R1 and R2, and the notes on the request book, at the link
/// layer. Each test was run on `6e3af00`'s product before the fix
/// (the original test log); R2's front call needs the new
/// parameter, which the old-code run supplies through a shim that ignores it.
///
/// - **R1** a request whose save reported a failure was shown as "not sent"
///   although BrigliaLink may hold it, and send it;
/// - **R2** a question answered after a wipe asked the computer in the new
///   chat of the same assistant.
final class SliceThreeRoundOneTests: XCTestCase {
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

    private func paired() async throws {
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("paired and reconciled") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        await until("a state document arrived") { await self.phone.snapshot.remote.state != nil }
    }

    private var commands: [String] { world.act { _, assistant, _ in assistant.requests.compactMap { $0.text("line") } } }

    private func phase(_ tag: UUID) async -> RemoteDesk.Phase? {
        await phone.snapshot.remote.records.first { $0.tag == tag }?.phase
    }

    private func ask(_ command: PhoneCommand) async -> UUID {
        let tag = UUID()
        let scope = await phone.snapshot.scope
        let asked = await phone.host.ask(.command(command), tag: tag, scope: scope)
        XCTAssertTrue(asked)
        return tag
    }

    private func settled(_ tag: UUID) async {
        await until("answered") {
            await self.phone.pass(seconds: 6)
            if case .done? = await self.phase(tag) { return true }
            return false
        }
    }

    // MARK: R1. A failed save is not proof that nothing was saved

    /// S3R1-1. The save writes the request and then reports a failure.
    /// BrigliaLink reads its file back, holds the request and sends it: the
    /// press says it is on its way (never "not sent"), the computer runs it
    /// once, and its answer is shown.
    func testRequestSavedDespiteAFailureIsOnItsWayAndAnsweredOnce() async throws {
        try await paired()
        phone.disk.failNextSaves(1, afterWriting: true)
        let tag = await ask(.moreToday(1))
        let first = await phase(tag)
        XCTAssertEqual(first, .waiting, "a request that is in the link's file is shown as not sent")
        await settled(tag)
        let done = await phase(tag)
        XCTAssertEqual(done, .done(ok: true, code: "done", lines: ["Done: /more1"]))
        XCTAssertEqual(commands, ["/more1"], "the computer did not run it exactly once")
    }

    /// S3R1-2 (control). The save fails before writing: the file proves the
    /// request is not there; "not sent", and the computer never runs it.
    func testRequestNotSavedIsNotSentAndNeverRuns() async throws {
        try await paired()
        phone.disk.failNextSaves(1)
        let tag = await ask(.moreToday(1))
        let first = await phase(tag)
        XCTAssertEqual(first, .notSent)
        await phone.pass(seconds: 30)
        XCTAssertTrue(commands.isEmpty, "a request that was not saved reached the computer")
    }

    /// S3R1-3. The save writes and reports a failure, and the file cannot be
    /// read back: not known yet (shown as such, never "not sent"); when the
    /// file can be read it is on its way, and its answer is shown once.
    func testRequestWhoseSaveIsNotKnownIsSettledFromTheFile() async throws {
        try await paired()
        phone.disk.failNextSaves(1, afterWriting: true, thenUnreadable: true)
        let tag = await ask(.moreToday(5))
        phone.disk.setUnreadable(false)
        await phone.pass(seconds: 2)
        let after = await phase(tag)
        XCTAssertNotEqual(after, .notSent, "a request the link holds was shown as not sent")
        await settled(tag)
        XCTAssertEqual(commands, ["/more5"])
        let done = await phase(tag)
        XCTAssertEqual(done, .done(ok: true, code: "done", lines: ["Done: /more5"]))
    }

    /// S3R1-3b. The save fails before writing and the file cannot be read
    /// back: not known yet; when the file can be read and does not hold the
    /// request, "not sent", and the computer never runs it.
    func testRequestWhoseSaveIsNotKnownAndNotInTheFileIsNotSent() async throws {
        try await paired()
        phone.disk.failNextSaves(1, thenUnreadable: true)
        let tag = await ask(.moreToday(10))
        phone.disk.setUnreadable(false)
        await until("settled from the file") {
            await self.phone.pass(seconds: 1)
            return await self.phase(tag) == .notSent
        }
        await phone.pass(seconds: 30)
        XCTAssertTrue(commands.isEmpty, "a request that was not saved reached the computer")
    }

    // MARK: R2. A question answers in its own chat or nowhere

    /// S3R1-5. "Restart?" is opened in the chat of this pairing. The
    /// computer is wiped and the phone learns the new generation (the same
    /// assistant, the same pairing). The answer asks nothing in the new chat.
    func testQuestionOpenedBeforeAWipeAsksNothingAfterIt() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await paired()
        await done(front)
        hop.run()
        let opened = try XCTUnwrap(front.chatIdentity)
        let before = await phone.snapshot.scope
        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        await until("the phone is in the new generation") {
            await self.phone.pass(seconds: 6)
            let snapshot = await self.phone.snapshot
            return snapshot.scope != nil && snapshot.scope != before && snapshot.reconciled && !snapshot.mustErase
        }
        await done(front)
        hop.run()
        XCTAssertNotEqual(front.chatIdentity, opened, "the test did not move to another chat")
        let tag = front.ask(.command(.restart), expected: opened)
        XCTAssertNil(tag, "a question of the chat before the wipe was asked")
        await done(front)
        await phone.pass(seconds: 6)
        XCTAssertTrue(commands.isEmpty, "the answer to a question of the chat before the wipe reached the computer")
        // In its own chat it is asked.
        let fresh = front.ask(.command(.restart), expected: front.chatIdentity)
        XCTAssertNotNil(fresh)
        await done(front)
        await until("asked") {
            await self.phone.pass(seconds: 2)
            return self.commands == ["/restart"]
        }
    }

    private func done(_ front: ChatFront) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            front.onHost { _ in continuation.resume() }
        }
    }

    // MARK: Notes

    /// S3R1-6. The spacing holds after an answer: the next reading is not
    /// sent within a second of the last one, answered or not.
    func testSpacingHoldsAfterAnAnswer() {
        var desk = RemoteDesk()
        desk.turn(to: ChatScope(assistant: "aa", device: "bb", wipe: 0))
        desk.asking("q1", now: 0)
        let answer = try? ControlMessage(.state, [.init("id", .string("q1")), .init("v", .integer(1)), .init("sections", .object([]))])
        XCTAssertTrue(desk.took(state: answer!, now: 10))
        desk.wantsState = true
        XCTAssertFalse(desk.shouldAsk(now: 11), "a reading was sent again within a second")
        XCTAssertTrue(desk.shouldAsk(now: 1_000))
    }

    /// S3R1-7. A result the book does not remember (after an app restart)
    /// still asks for a new reading.
    func testResultTheBookDoesNotRememberAsksForANewReading() async throws {
        try await paired()
        world.act { _, assistant, _ in assistant.answerRequests = false }
        _ = await ask(.exportMind(lite: false))
        await until("the computer has it") { self.commands.count == 1 }
        await phone.restart()
        await until("reconciled after the restart") {
            await self.phone.pass(seconds: 6)
            return await self.phone.snapshot.reconciled
        }
        // The readings asked so far are answered (none is left to be asked
        // again), and only then the unremembered command's result arrives.
        await until("the reading after the restart reached the computer") {
            await self.phone.pass(seconds: 1)
            return self.world.act { _, assistant, _ in
                assistant.heldRequests.contains { item in
                    if case .request(let message) = item.kind { return message.type == .stateGet } else { return false }
                }
            }
        }
        world.act { _, assistant, _ in assistant.answerRequests = true }
        let readings = world.act { _, assistant, _ in assistant.requests.filter { $0.type == .stateGet }.count }
        world.act { _, assistant, now in assistant.answerHeldRequests(now: now) }
        await until("read again after the unremembered result") {
            await self.phone.pass(seconds: 2)
            return self.world.act { _, assistant, _ in assistant.requests.filter { $0.type == .stateGet }.count } > readings
        }
    }
}
