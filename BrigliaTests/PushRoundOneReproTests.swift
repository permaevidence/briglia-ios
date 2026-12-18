import BrigliaLink
import XCTest

/// Codex round 1 on the push slice:
/// The first six (R2a, R2b, R3a, R3b, R4a, R4b) were written
/// before any fix and failed on the earlier revision
/// (the original test log); the rest cover
/// the cases the review listed as unwitnessed.
///
/// - R2: a nonce that beats the 202 is used (and only for its own token and
///   attempt); a nonce after the 120 s is refused without a tick; a stale
///   `/register` answer is dropped.
/// - R3: after a 410 the dead token's capability is unusable on disk too; no
///   registration until Apple's callback; the same bytes are registered again
///   only after a growing wait (1 h, 6 h, then a day), also across a restart;
///   a new token at once; a tombstone that cannot be written still blocks
///   reuse in this run.
/// - R4: expiry withdraws the offer after an awaited answer and when the
///   offer is read; the host forgets an address that reaches it expired.
/// - A kept capability of the wrong syntax is not reused (round-1 note).
final class PushRoundOneReproTests: XCTestCase {
    private static let service = PushService.parse(address: "https://push.example.workers.dev", environment: "sandbox")!
    private static let deviceToken = Data(repeating: 0xAB, count: 32)
    private static let hex = String(repeating: "ab", count: 32)
    private static let newToken = Data(repeating: 0xCD, count: 32)

    private func record(days: Double, _ clock: DateClock, capability: String = "v1.kept") -> PushEnrollmentRecord {
        PushEnrollmentRecord(service: Self.service.address.absoluteString, environment: "sandbox", token: Self.hex,
                             capability: capability, expires: clock.now.addingTimeInterval(days * 86_400))
    }

    // MARK: R2

    /// R2 (a): the nonce reaches the phone before the 202 of `/register`.
    func testR2aANonceThatComesBeforeTheRegistersAnswerIsUsed() async throws {
        var checks = Checks()
        let clock = DateClock()
        let worker = HeldRegisterWorker()
        worker.confirmAnswer = .enrolled(capability: "v1.new", expires: clock.now.addingTimeInterval(60 * 86_400))
        let sink = Sink()
        let push = PushEnrollment(service: Self.service, worker: worker, store: MemoryEnrollmentStore(), now: { clock.now },
                                  publish: { sink.take($0) })
        let registering = Task { await push.tokenArrived(Self.deviceToken) }
        await checks.eventually("the registration is under way") { worker.registerCalls == 1 }
        let early = await push.nonceArrived("early-nonce")
        worker.releaseRegister()
        await registering.value
        await checks.eventually("the early nonce was confirmed", timeout: 2) { worker.confirmedNonces == ["early-nonce"] }
        let offered = await push.offered
        checks.equal(offered?.capability, "v1.new", "no capability came of the early nonce (taken: \(early))")
        try checks.done()
    }

    /// R2, the other order under a held `/register`: the 202 first, then the nonce.
    func testR2NonceAfterAHeldRegistersAnswerIsUsed() async throws {
        var checks = Checks()
        let clock = DateClock()
        let worker = HeldRegisterWorker()
        worker.confirmAnswer = .enrolled(capability: "v1.after", expires: clock.now.addingTimeInterval(60 * 86_400))
        let push = PushEnrollment(service: Self.service, worker: worker, store: MemoryEnrollmentStore(), now: { clock.now },
                                  publish: { _ in })
        let registering = Task { await push.tokenArrived(Self.deviceToken) }
        await checks.eventually("the registration is under way") { worker.registerCalls == 1 }
        worker.releaseRegister()
        await registering.value
        let took = await push.nonceArrived("after-nonce")
        checks.isTrue(took, "the nonce after the 202 was not taken")
        checks.equal(worker.confirmedNonces, ["after-nonce"])
        try checks.done()
    }

    /// R2: a nonce held for one token's registration is never used for the next token's.
    func testR2AHeldNonceIsDroppedWhenTheTokenChanges() async throws {
        var checks = Checks()
        let clock = DateClock()
        let worker = HeldRegisterWorker()
        worker.holdFirstOnly = true
        worker.confirmAnswer = .enrolled(capability: "v1.x", expires: clock.now.addingTimeInterval(60 * 86_400))
        let push = PushEnrollment(service: Self.service, worker: worker, store: MemoryEnrollmentStore(), now: { clock.now },
                                  publish: { _ in })
        let first = Task { await push.tokenArrived(Self.deviceToken) }
        await checks.eventually("the first registration is under way") { worker.registerCalls == 1 }
        _ = await push.nonceArrived("first-token-nonce")
        await push.tokenArrived(Self.newToken)
        worker.releaseRegister()
        await first.value
        checks.equal(worker.confirmedNonces, [], "the first token's nonce was confirmed for the new token")
        let phase = await push.phase
        checks.equal(phase, .awaitingNonce(since: clock.now), "the new token's registration was disturbed")
        try checks.done()
    }

    /// R2: an answer of `/register` for a token that changed meanwhile is dropped
    /// (a 410 for the old token must not touch the new one).
    func testR2AStaleRegisterAnswerIsDropped() async throws {
        var checks = Checks()
        let clock = DateClock()
        let worker = HeldRegisterWorker()
        worker.holdFirstOnly = true
        worker.firstAnswer = .tokenGone
        let store = MemoryEnrollmentStore()
        let gone = Sink()
        let push = PushEnrollment(service: Self.service, worker: worker, store: store, now: { clock.now },
                                  publish: { _ in }, tokenGone: { gone.take(nil) })
        let first = Task { await push.tokenArrived(Self.deviceToken) }
        await checks.eventually("the first registration is under way") { worker.registerCalls == 1 }
        await push.tokenArrived(Self.newToken)
        worker.releaseRegister()
        await first.value
        let phase = await push.phase
        checks.equal(phase, .awaitingNonce(since: clock.now), "the stale 410 changed the new token's state")
        checks.equal(gone.count, 0, "Apple was asked again for a stale answer")
        checks.isNil(store.record, "a tombstone was written for a stale answer")
        try checks.done()
    }

    /// R2 (b): a nonce after the 120 s, with no tick in between.
    func testR2bANonceAfterTheWaitIsRefusedWithoutATick() async throws {
        var checks = Checks()
        let clock = DateClock()
        let worker = FakeWorker()
        worker.registerAnswers = [.accepted]
        worker.confirmAnswers = [.enrolled(capability: "v1.late", expires: clock.now.addingTimeInterval(60 * 86_400))]
        let push = PushEnrollment(service: Self.service, worker: worker, store: MemoryEnrollmentStore(), now: { clock.now },
                                  publish: { _ in })
        await push.tokenArrived(Self.deviceToken)
        clock.pass(121)
        let took = await push.nonceArrived("late")
        checks.isFalse(took, "a nonce 121 s after the 202 was taken")
        checks.equal(worker.confirmed.count, 0, "a nonce 121 s after the 202 was sent to the Worker")
        try checks.done()
    }

    // MARK: R3

    /// R3 (a): after a 410 the kept record is not reused at the next start.
    func testR3aACapabilityOfATokenAppleCalledDeadIsNotReusedAfterARestart() async throws {
        var checks = Checks()
        let clock = DateClock()
        let store = MemoryEnrollmentStore()
        store.record = record(days: 5, clock)
        let worker = FakeWorker()
        worker.registerAnswers = [.tokenGone, .unavailable]
        let first = PushEnrollment(service: Self.service, worker: worker, store: store, now: { clock.now }, publish: { _ in })
        await first.tokenArrived(Self.deviceToken)
        let withdrawn = await first.offered
        checks.isNil(withdrawn, "not withdrawn in memory")
        let second = PushEnrollment(service: Self.service, worker: worker, store: store, now: { clock.now }, publish: { _ in })
        await second.tokenArrived(Self.deviceToken)
        let again = await second.offered
        checks.isNil(again, "the dead token's capability is offered again after a restart")
        try checks.done()
    }

    /// R3 (b): after a 410 the dead token is not registered again with no new token from Apple.
    func testR3bAfterA410NothingIsRegisteredUntilAppleGivesAToken() async throws {
        var checks = Checks()
        let clock = DateClock()
        let worker = FakeWorker()
        worker.registerAnswers = [.tokenGone, .accepted]
        let push = PushEnrollment(service: Self.service, worker: worker, store: MemoryEnrollmentStore(), now: { clock.now },
                                  publish: { _ in })
        await push.tokenArrived(Self.deviceToken)
        clock.pass(61)
        await push.tick()
        checks.equal(worker.registered.count, 1, "the dead token was registered again without Apple's callback")
        let wants = await push.wantsAppleToken
        checks.isTrue(wants, "Apple is not to be asked again")
        try checks.done()
    }

    /// R3: Apple gives the same dead bytes again: registered again only after
    /// 1 h, then 6 h, then a day (also across a restart, from the tombstone).
    func testR3TheSameDeadTokenIsRegisteredAgainOnlyAfterAGrowingWait() async throws {
        var checks = Checks()
        let clock = DateClock()
        let store = MemoryEnrollmentStore()
        let worker = FakeWorker()
        worker.registerAnswers = [.tokenGone, .tokenGone, .tokenGone, .accepted]
        let push = PushEnrollment(service: Self.service, worker: worker, store: store, now: { clock.now }, publish: { _ in })
        await push.tokenArrived(Self.deviceToken)
        checks.equal(store.record?.dead, true, "no tombstone")
        await push.tokenArrived(Self.deviceToken)   // Apple's callback: the same bytes
        var phase = await push.phase
        checks.equal(phase, .waiting(until: clock.now.addingTimeInterval(3_600)), "not one hour after the first 410")
        clock.pass(3_599)
        await push.tick()
        checks.equal(worker.registered.count, 1, "registered again before the hour")
        clock.pass(1)
        await push.tick()
        checks.equal(worker.registered.count, 2, "not registered again after the hour")
        await push.tokenArrived(Self.deviceToken)
        phase = await push.phase
        checks.equal(phase, .waiting(until: clock.now.addingTimeInterval(21_600)), "not six hours after the second 410")
        checks.equal(store.record?.strikes, 2, "the tombstone does not count the 410s")
        // A restart: the tombstone's wait holds, no registration at once.
        let restarted = PushEnrollment(service: Self.service, worker: worker, store: store, now: { clock.now }, publish: { _ in })
        await restarted.tokenArrived(Self.deviceToken)
        checks.equal(worker.registered.count, 2, "registered at once after a restart")
        clock.pass(21_600)
        await restarted.tick()
        checks.equal(worker.registered.count, 3, "not registered after the tombstone's wait")
        await restarted.tokenArrived(Self.deviceToken)
        phase = await restarted.phase
        checks.equal(phase, .waiting(until: clock.now.addingTimeInterval(86_400)), "not a day after the third 410")
        try checks.done()
    }

    /// R3: after a 410 a new token from Apple is registered at once.
    func testR3ANewTokenAfterA410IsRegisteredAtOnce() async throws {
        var checks = Checks()
        let clock = DateClock()
        let worker = FakeWorker()
        worker.registerAnswers = [.tokenGone, .accepted]
        let push = PushEnrollment(service: Self.service, worker: worker, store: MemoryEnrollmentStore(), now: { clock.now },
                                  publish: { _ in })
        await push.tokenArrived(Self.deviceToken)
        await push.tokenArrived(Self.newToken)
        checks.equal(worker.registered.map(\.token), [Self.hex, String(repeating: "cd", count: 32)], "the new token was not registered")
        let wants = await push.wantsAppleToken
        checks.isFalse(wants, "Apple is still to be asked")
        try checks.done()
    }

    /// R3: the tombstone cannot be written: the dead token's capability is
    /// still never reused in this run.
    func testR3ATombstoneThatCannotBeWrittenStillBlocksReuseInThisRun() async throws {
        var checks = Checks()
        let clock = DateClock()
        let store = RefusingStore(record(days: 5, clock))
        let worker = FakeWorker()
        worker.registerAnswers = [.tokenGone, .unavailable, .unavailable]
        let push = PushEnrollment(service: Self.service, worker: worker, store: store, now: { clock.now }, publish: { _ in })
        await push.tokenArrived(Self.deviceToken)
        let counted = await push.counted
        checks.equal(counted["tombstoneFailed"], 1, "the failed tombstone was not noticed")
        await push.tokenArrived(Self.newToken)
        await push.tokenArrived(Self.deviceToken)
        let offered = await push.offered
        checks.isNil(offered, "the dead token's capability was reused in the same run")
        try checks.done()
    }

    // MARK: R4

    /// R4 (a): the old capability expires while a renewal's `/confirm` is held.
    func testR4aACapabilityThatExpiresDuringAnAwaitedAnswerIsWithdrawn() async throws {
        var checks = Checks()
        let clock = DateClock()
        let store = MemoryEnrollmentStore()
        store.record = record(days: 2, clock)
        let worker = FakeWorker()
        worker.registerAnswers = [.accepted]
        worker.confirmAnswers = [.unavailable]
        worker.holdConfirm = true
        let sink = Sink()
        let push = PushEnrollment(service: Self.service, worker: worker, store: store, now: { clock.now }, publish: { sink.take($0) })
        await push.tokenArrived(Self.deviceToken)
        let confirming = Task { await push.nonceArrived("n") }
        await checks.eventually("the confirmation is under way") { worker.confirmed.count == 1 }
        clock.pass(3 * 86_400)
        worker.release()
        _ = await confirming.value
        checks.isNil(sink.last ?? nil, "the expired capability was not withdrawn after the awaited answer")
        let offered = await push.offered
        checks.isNil(offered, "an expired capability is still offered after the awaited answer")
        try checks.done()
    }

    /// R4: the offer is read after the end, with no tick.
    func testR4TheOfferIsWithdrawnWhenReadAfterItsEnd() async throws {
        var checks = Checks()
        let clock = DateClock()
        let store = MemoryEnrollmentStore()
        store.record = record(days: 20, clock)
        let sink = Sink()
        let push = PushEnrollment(service: Self.service, worker: FakeWorker(), store: store, now: { clock.now }, publish: { sink.take($0) })
        await push.tokenArrived(Self.deviceToken)
        checks.equal((sink.last ?? nil)?.expires, clock.now.addingTimeInterval(20 * 86_400), "the offer does not carry its end")
        clock.pass(20 * 86_400)
        let offered = await push.offered
        checks.isNil(offered, "offered after its end")
        checks.isNil(sink.last ?? nil, "not withdrawn from the host")
        try checks.done()
    }

    /// R4 (b): a push address that reaches the host after its end is not registered;
    /// one whose end is ahead is (the control).
    func testR4bAnAddressThatReachesTheHostExpiredIsNotRegistered() async throws {
        var checks = Checks()
        let world = TestWorld(clock: ManualClock())
        let phone = TestPhone(world: world)
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await checks.eventually("paired and reconciled") { let s = await phone.snapshot; return s.phase == .paired && s.reconciled }
        let hostNow = Date(timeIntervalSince1970: Double(world.clock.current.milliseconds) / 1000)
        let expired = PushToken(token: Self.hex, capability: "v1.expired", environment: "sandbox", expires: hostNow.addingTimeInterval(-1))
        await phone.host.setPushToken(expired)
        for _ in 0..<12 where world.pushRegistrations.isEmpty { await phone.pass(seconds: 1) }
        checks.equal(world.pushRegistrations.count, 0, "the host registered an address whose capability had ended")
        let valid = PushToken(token: Self.hex, capability: "v1.valid", environment: "sandbox", expires: hostNow.addingTimeInterval(86_400))
        await phone.host.setPushToken(valid)
        for _ in 0..<12 where world.pushRegistrations.isEmpty { await phone.pass(seconds: 1) }
        await checks.eventually("the valid address is registered") { world.pushRegistrations.count == 1 }
        checks.equal(world.pushRegistrations.first?.capability, "v1.valid")
        await phone.host.stop()
        try checks.done()
    }

    // MARK: Round-1 note

    /// A kept capability the computer would refuse is not reused.
    func testAKeptCapabilityOfTheWrongSyntaxIsNotReused() async throws {
        var checks = Checks()
        let clock = DateClock()
        let store = MemoryEnrollmentStore()
        store.record = record(days: 30, clock, capability: "v1 with spaces")
        let worker = FakeWorker()
        worker.registerAnswers = [.unavailable]
        let push = PushEnrollment(service: Self.service, worker: worker, store: store, now: { clock.now }, publish: { _ in })
        await push.tokenArrived(Self.deviceToken)
        let offered = await push.offered
        checks.isNil(offered, "a capability with spaces was reused")
        checks.equal(worker.registered.count, 1, "not registered anew")
        try checks.done()
    }
}

/// A Worker whose `/register` answers only when released (the first call
/// only, with `holdFirstOnly`; later calls answer `.accepted` at once).
final class HeldRegisterWorker: PushWorker, @unchecked Sendable {
    private let lock = NSCondition()
    private var held = true
    private var _registerCalls = 0
    private var _confirmed: [String] = []
    var holdFirstOnly = false
    var firstAnswer: PushWorkerAnswer = .accepted
    var confirmAnswer: PushWorkerAnswer = .unavailable
    var registerCalls: Int { lock.lock(); defer { lock.unlock() }; return _registerCalls }
    var confirmedNonces: [String] { lock.lock(); defer { lock.unlock() }; return _confirmed }
    func releaseRegister() { lock.lock(); held = false; lock.broadcast(); lock.unlock() }

    func register(token: String, environment: String) async -> PushWorkerAnswer {
        lock.lock(); _registerCalls += 1; let call = _registerCalls; lock.unlock()
        if holdFirstOnly && call > 1 { return .accepted }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                self.lock.lock()
                while self.held { self.lock.wait() }
                self.lock.unlock()
                done.resume()
            }
        }
        return call == 1 ? firstAnswer : .accepted
    }

    func confirm(token: String, environment: String, nonce: String) async -> PushWorkerAnswer {
        lock.lock(); _confirmed.append(nonce); lock.unlock()
        return confirmAnswer
    }
}

/// A store that holds a record and refuses every write.
final class RefusingStore: PushEnrollmentStore, @unchecked Sendable {
    private let kept: PushEnrollmentRecord
    init(_ record: PushEnrollmentRecord) { kept = record }
    func load() -> Stored<PushEnrollmentRecord> { .value(kept) }
    func save(_ record: PushEnrollmentRecord) throws { throw DurableFile.Failure(step: "write", code: EIO) }
}
