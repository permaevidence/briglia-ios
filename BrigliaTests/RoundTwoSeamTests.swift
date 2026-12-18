import BrigliaLink
import CoreVideo
import XCTest

/// Codex's review of the app's second slice (2026-11-17), the
/// findings whose fix is a call the product did not have: what a question
/// on the screen acts on (**R6**), and what a pairing attempt may still do
/// after its screen was closed (**R7**). Beside them: what the interface
/// says when it is not known whether a request to delete a chat was saved.
///
/// The reviewed product has none of these calls, so these tests cannot be
/// run on it as they are. What they are the checks of was reproduced on
/// it by tests written for its own calls (`deleteCurrentChat`, `pair`
/// without a ticket, the camera's old reader): they are kept, with their
/// run, in the original test log.
final class RoundTwoSeamTests: XCTestCase {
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

    private var bree: String { world.act { _, assistant, _ in assistant.publicKey.hex } }

    private func done(_ front: ChatFront) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            front.onHost { _ in continuation.resume() }
        }
    }

    private func stored(_ assistant: String) -> [ChatRow] {
        guard case .value(let rows) = phone.chat.inner.rows(of: assistant) else {
            XCTFail("the chat cannot be read")
            return []
        }
        return rows
    }

    private func pairedAndReconciled() async {
        await until("paired and reconciled") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
    }

    private var requestsAtTheRelay: Int { world.act { room, _, _ in room.relay.storedCount } }

    // MARK: R2. The duty when it could not be recorded while paired

    /// The record of what is owed cannot be written while the phone is
    /// paired (the store refuses that write). What is from before the
    /// wipe is not shown all the same (the pairing of this moment says
    /// so); and when the pairing ends, the step that ends it records the
    /// duty itself: after "forget" it is still not shown, and it is
    /// erased.
    func testWhatIsFromBeforeAWipeIsUnseenWhileItsDutyCannotBeRecordedAndIsOwedByTheEndOfThePairingItself() async throws {
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        try world.act { _, assistant, now in try assistant.post("from before the wipe", now: now) }
        await until("shown") { await self.phone.rows.count == 1 }
        let bree = self.bree
        var device = try XCTUnwrap(world.device?.key)
        try world.act { _, assistant, now in try assistant.unpair(device, now: now) }
        await until("removed") { await self.phone.snapshot.phase == .unpaired }
        try world.act { _, assistant, now in try assistant.wipe(now: now) }

        phone.chat.failNextOwePurges(100)
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        guard case .value(let before) = phone.chat.inner.purges() else { return XCTFail("the store cannot be read") }
        XCTAssertTrue(before.isEmpty, "the test's record was written")
        XCTAssertEqual(stored(bree).map(\.text), ["from before the wipe"])
        XCTAssertTrue(phone.kept.isEmpty, "what is from before a wipe is shown while its duty cannot be recorded")

        // The pairing ends (the computer removes the phone): the duty is
        // recorded by that very step.
        device = try XCTUnwrap(phone.keys.current?.publicKey)
        try world.act { _, assistant, now in try assistant.unpair(device, now: now) }
        await until("removed") { await self.phone.snapshot.phase == .unpaired }
        XCTAssertTrue(phone.kept.isEmpty, "after the pairing ended, what is from before the wipe is shown again")
        await until("erased with no pairing") {
            await self.phone.pass(seconds: 2)
            return self.stored(bree).isEmpty
        }
        guard case .value(let after) = phone.chat.inner.purges() else { return XCTFail("the store cannot be read") }
        XCTAssertTrue(after.isEmpty, "the duty is still recorded after it was done")
    }

    // MARK: R6. A question acts on the assistant it was opened for

    /// "Forget this assistant?" is about a pairing. Answered after that
    /// pairing ended and another one with the same assistant began, it
    /// does not end the new one.
    func testForgetIsForThePairingTheQuestionWasOpenedAbout() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        hop.run()
        let bree = self.bree
        let asked = try XCTUnwrap(front.pairing(with: bree), "the test's phone is not paired")
        XCTAssertNil(front.pairing(with: String(repeating: "c", count: 64)))

        // That pairing ends, and another one with the same assistant begins.
        _ = await phone.host.forget()
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        hop.run()
        XCTAssertNotEqual(front.pairing(with: bree), asked)

        // The old question is answered.
        front.forget(assistant: bree, device: asked)
        await done(front)
        hop.run()
        let snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .paired, "the answer to a question about a pairing that ended ended another pairing")
        // And the question about this pairing ends it.
        front.forget(assistant: bree, device: front.pairing(with: bree))
        await done(front)
        hop.run()
        XCTAssertNil(front.scope)
    }

    // MARK: R7. A pairing attempt belongs to its screen

    /// The host is busy; a code is handed over (the camera read it); the
    /// screen is closed before the host gets to the code. Nothing is
    /// done: no key is saved, the link's file is not written, nothing is
    /// transmitted. (Found by Codex: closing the screen gave up only a
    /// pairing the host had already reported; a code on its way made a
    /// key and a request with no screen.)
    func testCodeWhoseScreenWasClosedBeforeTheHostGotToItMakesNoKeyAndNoRequest() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        await phone.host.start()
        hop.run()
        let code = try world.offer()
        let keys = phone.keys.saves, saves = phone.disk.saves, stored = requestsAtTheRelay, opened = world.everOpened

        // The host is kept busy: what is asked of it waits.
        let gate = Gate()
        front.onHost { _ in await gate.wait() }
        let ticket = PairingTicket()
        let answer = Answer()
        front.pair(code: code, ticket: ticket) { answer.set($0) }
        // The screen closes.
        front.cancel(ticket)
        gate.open()
        await done(front)
        hop.run()

        XCTAssertEqual(answer.refusal, .withdrawn)
        XCTAssertEqual(phone.keys.saves, keys, "a key was saved for a pairing whose screen was closed")
        XCTAssertEqual(phone.disk.saves, saves, "the link's file was written for a pairing whose screen was closed")
        await phone.pass(seconds: 6)
        XCTAssertEqual(requestsAtTheRelay, stored, "a request was transmitted for a pairing whose screen was closed")
        XCTAssertEqual(world.everOpened, opened, "a connection was opened for a pairing whose screen was closed")
        let snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired)
        XCTAssertNil(snapshot.assistant)
        XCTAssertNil(ticket.device)
    }

    /// The host got to the code first (the request is made; the interface
    /// has not even heard of it yet), then the screen is closed: that
    /// request is given up, by its own key.
    func testClosingTheScreenGivesUpTheRequestItsCodeAlreadyMade() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        await phone.host.start()
        world.act { _, assistant, _ in assistant.stop() }
        let ticket = PairingTicket()
        front.pair(code: try world.offer(), ticket: ticket) { _ in }
        await done(front)
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .pairing)
        XCTAssertEqual(ticket.device, phone.keys.current?.publicKey.hex)
        // (Nothing of it has reached the interface: `hop` was not run.)
        XCTAssertNotEqual(front.snapshot.phase, .pairing)

        front.cancel(ticket)
        await done(front)
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .unpaired, "a request whose screen was closed is still being made")
        XCTAssertNil(snapshot.assistant)
    }

    /// A ticket gives up its own request and nothing else: not a request
    /// made since under another key, and not a pairing that was answered.
    func testTicketGivesUpItsOwnRequestAndNoOther() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        await phone.host.start()
        world.act { _, assistant, _ in assistant.stop() }
        let first = PairingTicket()
        front.pair(code: try world.offer(), ticket: first) { _ in }
        await done(front)
        let second = PairingTicket()
        front.pair(code: try world.offer(), ticket: second) { _ in }
        await done(front)
        XCTAssertNotEqual(first.device, second.device)

        // The first screen's late closing.
        front.cancel(first)
        await done(front)
        var snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .pairing, "an old ticket gave up a request that is not its own")
        XCTAssertEqual(phone.keys.current?.publicKey.hex, second.device)

        // The computer answers: paired. Closing the screen then ends nothing.
        world.act { _, assistant, now in assistant.start(now: now) }
        await pairedAndReconciled()
        front.cancel(second)
        await done(front)
        snapshot = await phone.snapshot
        XCTAssertEqual(snapshot.phase, .paired, "closing the pairing screen ended a pairing that was answered")
    }

    /// The camera reads a code from a frame and hands it to the screen on
    /// the main queue, a moment later. A scanner that was stopped in
    /// between (the screen was closed) is handed nothing. (Found by
    /// Codex: the delivery that was already queued called the closed
    /// screen, which started a pairing.) No camera is needed for this:
    /// the frame is a picture of the computer's own code.
    @MainActor
    func testCodeTheCameraReadIsNotHandedToAScannerThatWasStopped() async throws {
        let fixture = try XCTUnwrap(CLIQRFixtures.all.first)
        let image = try XCTUnwrap(CodeImageTests.picture(CodeImageTests.modules(fromTerminal: fixture.terminal), scale: 6))
        let frame = try XCTUnwrap(RoundTwoSeamTests.frame(of: image))
        XCTAssertEqual(CodeImage.codes(in: frame), [fixture.text], "the test's frame is not read as the code")

        // The control: a scanner that is still there is handed the code, once.
        let seen = Seen()
        let reader = CodeReader(onCode: { seen.add($0) }, onRefused: {})
        for _ in 0..<CodeReader.stride * 3 { reader.look(at: frame) }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(seen.codes, [fixture.text], "the test's reader hands no code on at all")

        // A scanner that is stopped while the code is on its way to the
        // main queue (this test is on it: nothing queued there has run).
        let late = Seen()
        let stopped = CodeReader(onCode: { late.add($0) }, onRefused: {})
        for _ in 0..<CodeReader.stride { stopped.look(at: frame) }
        stopped.stop()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(late.codes, [], "a code was handed to a scanner that had been stopped")
        // And it reads no further frame.
        for _ in 0..<CodeReader.stride * 3 { stopped.look(at: frame) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(late.codes, [])
    }

    static func frame(of image: CGImage) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(nil, image.width, image.height, kCVPixelFormatType_32BGRA, attributes, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return buffer
    }

    // MARK: What is said when it is not known whether a deletion was recorded

    /// The request to delete a chat is written, the write reports a
    /// failure, and the list cannot be read: not known. The interface
    /// does not say "it could not be saved" (it may have been): it says
    /// that it is not known, and stops saying it when the host has the
    /// request on the disk. One that was read back and is not there is
    /// "not deleted", as before.
    func testRequestToDeleteOfWhichItIsNotKnownWhetherItWasSavedIsSaidAsThatAndTakenBackWhenItIsKnown() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await pairedAndReconciled()
        try world.act { _, assistant, now in try assistant.post("the chat", now: now) }
        await until("shown") { await self.phone.rows.count == 1 }
        hop.run()
        let bree = self.bree

        phone.chat.failNextOwes(1, afterWriting: true)
        phone.chat.setDutiesUnreadable(true)
        front.delete(assistant: bree)
        await done(front)
        hop.run()
        XCTAssertEqual(front.complaint, .deleteUnknown(assistant: bree), "what is said is not \"it is not known\"")
        XCTAssertEqual(front.snapshot.unsettledDeletions, [bree])
        XCTAssertTrue(front.display(for: bree).live.isEmpty, "a chat whose deletion may be owed is shown")

        phone.chat.setDutiesUnreadable(false)
        await until("deleted") {
            await self.phone.pass(seconds: 2)
            return self.stored(bree).isEmpty
        }
        hop.run()
        XCTAssertNil(front.complaint, "\"it is not known whether the request was saved\" is still said after the chat was deleted")
        XCTAssertEqual(front.snapshot.unsettledDeletions, [])

        // Read back and not there: not deleted, and said so.
        try world.act { _, assistant, now in try assistant.post("the chat again", now: now) }
        await until("shown") {
            await self.phone.pass(seconds: 1)
            return await self.phone.rows.count == 1
        }
        hop.run()
        phone.chat.failNextOwes(1)
        front.delete(assistant: bree)
        await done(front)
        hop.run()
        XCTAssertEqual(front.complaint, .notDeleted(assistant: bree))
        XCTAssertEqual(front.display(for: bree).live.map(\.text), ["the chat again"], "a chat that was not deleted is not shown again")
        XCTAssertEqual(stored(bree).map(\.text), ["the chat again"])
    }
}

/// Keeps the host's queue busy until the test opens it.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if opened {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func open() {
        lock.lock()
        opened = true
        let all = waiters
        waiters = []
        lock.unlock()
        for waiter in all { waiter.resume() }
    }
}

private final class Answer: @unchecked Sendable {
    private let lock = NSLock()
    private var value: PhoneHost.Refusal?
    private var answered = false
    func set(_ refusal: PhoneHost.Refusal?) { lock.lock(); value = refusal; answered = true; lock.unlock() }
    var refusal: PhoneHost.Refusal? { lock.lock(); defer { lock.unlock() }; return value }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    func add(_ code: String) { lock.lock(); all.append(code); lock.unlock() }
    var codes: [String] { lock.lock(); defer { lock.unlock() }; return all }
}
