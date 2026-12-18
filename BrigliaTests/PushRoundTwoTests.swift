import BrigliaLink
import XCTest

/// Codex round 2 on the push slice:
/// The guards it listed as unwitnessed. (R1 itself is held by
/// the compiler, `PushAddressSink`, and by `tools/release-check.sh`; its
/// witnesses are the release-check planted bugs S20 to S24.)
///
/// - Two early nonces: the first is kept, the second ignored, and the early
///   call returns false.
/// - An early nonce older than 120 s when the 202 comes is not confirmed.
/// - An early nonce is dropped after an answer other than 202, and not used
///   by the next 202.
/// - No second `/register` for the same token while one is under way (a
///   same-bytes callback or a tick).
/// - A capability that expires during a held `/register` is withdrawn when
///   it answers.
/// - A 100-byte token (200 hex characters) is registered.
/// - A tombstone of another Worker or environment is not restored at a start.
final class PushRoundTwoTests: XCTestCase {
    private static let service = PushService.parse(address: "https://push.example.workers.dev", environment: "sandbox")!
    private static let deviceToken = Data(repeating: 0xAB, count: 32)
    private static let hex = String(repeating: "ab", count: 32)

    func testOfTwoEarlyNoncesTheFirstIsKeptAndTheEarlyCallSaysNo() async throws {
        var checks = Checks()
        let clock = DateClock()
        let worker = HeldRegisterWorker()
        worker.confirmAnswer = .enrolled(capability: "v1.first", expires: clock.now.addingTimeInterval(60 * 86_400))
        let push = PushEnrollment(service: Self.service, worker: worker, store: MemoryEnrollmentStore(), now: { clock.now },
                                  publish: { _ in })
        let registering = Task { await push.tokenArrived(Self.deviceToken) }
        await checks.eventually("the registration is under way") { worker.registerCalls == 1 }
        let first = await push.nonceArrived("first-nonce")
        let second = await push.nonceArrived("second-nonce")
        checks.isFalse(first, "the early call said a capability came of it")
        checks.isFalse(second, "the second early call said a capability came of it")
        worker.releaseRegister()
        await registering.value
        await checks.eventually("a nonce was confirmed", timeout: 2) { !worker.confirmedNonces.isEmpty }
        checks.equal(worker.confirmedNonces, ["first-nonce"], "not the first early nonce alone")
        try checks.done()
    }

    func testAnEarlyNonceOlderThanTheWaitIsNotConfirmed() async throws {
        var checks = Checks()
        let clock = DateClock()
        let worker = HeldRegisterWorker()
        worker.confirmAnswer = .enrolled(capability: "v1.late", expires: clock.now.addingTimeInterval(60 * 86_400))
        let push = PushEnrollment(service: Self.service, worker: worker, store: MemoryEnrollmentStore(), now: { clock.now },
                                  publish: { _ in })
        let registering = Task { await push.tokenArrived(Self.deviceToken) }
        await checks.eventually("the registration is under way") { worker.registerCalls == 1 }
        _ = await push.nonceArrived("early")
        clock.pass(120)
        worker.releaseRegister()
        await registering.value
        checks.equal(worker.confirmedNonces, [], "a nonce 120 s old at the 202 was confirmed")
        let phase = await push.phase
        checks.equal(phase, .awaitingNonce(since: clock.now), "not awaiting a fresh nonce")
        try checks.done()
    }

    func testAnEarlyNonceIsDroppedAfterAnAnswerOtherThan202() async throws {
        var checks = Checks()
        let clock = DateClock()
        let worker = HeldRegisterWorker()
        worker.firstAnswer = .unavailable
        worker.confirmAnswer = .enrolled(capability: "v1.x", expires: clock.now.addingTimeInterval(60 * 86_400))
        let push = PushEnrollment(service: Self.service, worker: worker, store: MemoryEnrollmentStore(), now: { clock.now },
                                  publish: { _ in })
        let registering = Task { await push.tokenArrived(Self.deviceToken) }
        await checks.eventually("the registration is under way") { worker.registerCalls == 1 }
        _ = await push.nonceArrived("early")
        worker.releaseRegister()
        await registering.value
        clock.pass(60)
        await push.tick()   // the second /register answers 202 at once
        checks.equal(worker.registerCalls, 2, "not registered again after the wait")
        checks.equal(worker.confirmedNonces, [], "the dropped early nonce was used by the next 202")
        try checks.done()
    }

    func testNoSecondRegistrationWhileOneIsUnderWay() async throws {
        var checks = Checks()
        let clock = DateClock()
        let worker = HeldRegisterWorker()
        let push = PushEnrollment(service: Self.service, worker: worker, store: MemoryEnrollmentStore(), now: { clock.now },
                                  publish: { _ in })
        let registering = Task { await push.tokenArrived(Self.deviceToken) }
        await checks.eventually("the registration is under way") { worker.registerCalls == 1 }
        // Not awaited while the first is held: with the guard gone each would
        // wait on a second held /register (the test would hang, not fail).
        // (Codex round 3, note) No fixed sleep: the check waits until either
        // both calls have returned (the guard held) or a second /register
        // has started (the guard is gone), whichever comes first.
        let done = Sink()
        let again = Task { await push.tokenArrived(Self.deviceToken); done.take(nil) }
        clock.pass(3_600)
        let tick = Task { await push.tick(); done.take(nil) }
        await checks.eventually("both calls returned, or a second /register started") {
            done.count == 2 || worker.registerCalls > 1
        }
        checks.equal(worker.registerCalls, 1, "a second /register started while one was under way")
        worker.releaseRegister()
        await registering.value
        await again.value
        await tick.value
        try checks.done()
    }

    func testACapabilityThatExpiresDuringAHeldRegisterIsWithdrawnWhenItAnswers() async throws {
        var checks = Checks()
        let clock = DateClock()
        let store = MemoryEnrollmentStore()
        store.record = PushEnrollmentRecord(service: Self.service.address.absoluteString, environment: "sandbox", token: Self.hex,
                                            capability: "v1.kept", expires: clock.now.addingTimeInterval(2 * 86_400))
        let worker = HeldRegisterWorker()
        worker.firstAnswer = .unavailable
        let sink = Sink()
        let push = PushEnrollment(service: Self.service, worker: worker, store: store, now: { clock.now }, publish: { sink.take($0) })
        let registering = Task { await push.tokenArrived(Self.deviceToken) }
        await checks.eventually("the renewal is under way") { worker.registerCalls == 1 }
        checks.equal((sink.last ?? nil)?.capability, "v1.kept", "not offered during the renewal")
        clock.pass(3 * 86_400)
        worker.releaseRegister()
        await registering.value
        checks.isNil(sink.last ?? nil, "the expired capability was not withdrawn when /register answered")
        try checks.done()
    }

    func testAHundredByteTokenIsRegistered() async throws {
        var checks = Checks()
        let clock = DateClock()
        let worker = FakeWorker()
        worker.registerAnswers = [.unavailable]
        let push = PushEnrollment(service: Self.service, worker: worker, store: MemoryEnrollmentStore(), now: { clock.now },
                                  publish: { _ in })
        await push.tokenArrived(Data(repeating: 0x0F, count: 100))
        checks.equal(worker.registered.map(\.token), [String(repeating: "0f", count: 100)], "a 100-byte token was not registered")
        try checks.done()
    }

    func testATombstoneOfAnotherWorkerOrEnvironmentIsNotRestored() async throws {
        var checks = Checks()
        let clock = DateClock()
        let cases = [("another environment", Self.service.address.absoluteString, "production"),
                     ("another Worker", "https://other.example", "sandbox")]
        for (what, service, environment) in cases {
            let store = MemoryEnrollmentStore()
            store.record = PushEnrollmentRecord(service: service, environment: environment, token: Self.hex, capability: "",
                                                expires: clock.now.addingTimeInterval(86_400), dead: true, strikes: 3)
            let worker = FakeWorker()
            worker.registerAnswers = [.unavailable]
            let push = PushEnrollment(service: Self.service, worker: worker, store: store, now: { clock.now }, publish: { _ in })
            await push.tokenArrived(Self.deviceToken)
            checks.equal(worker.registered.count, 1, "\(what): the tombstone's wait was restored")
        }
        try checks.done()
    }
}
