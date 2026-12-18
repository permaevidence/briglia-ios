import BrigliaLink
import XCTest

/// The push slice (plan §7.1 steps 1 and 2, the Worker's contract of the
/// coordinator's brief, 2026-11-29): the phone registers Apple's token with
/// the Worker and hands the capability it is given to the host.
///
/// - PW1: no push service unless the build-time constant is a plain `https`
///   address and the environment one of Apple's two.
/// - PW2: the happy path (register → nonce → confirm → the push address,
///   lowercase hex, the configuration's environment; kept on disk).
/// - PW3: a nonce the Worker refuses gives nothing and registers again later.
/// - PW4: the Worker down: asked again after 1 min, then 5 min.
/// - PW5, PW6: a new token is registered anew; what comes back for the old
///   one is dropped.
/// - PW7, PW8: renewal before expiry (offered meanwhile); an expired
///   capability is never offered.
/// - PW9: a kept capability is reused only for the same token, Worker and
///   environment.
/// - PW10: a nonce is taken only while one is awaited, for at most 120 s.
/// - PW11: a capability the computer would refuse (over 200 characters, not
///   printable ASCII) or already expired is not offered.
/// - PW12: the Worker over HTTP (a fake one, `URLProtocol`): the requests
///   are the contract's, every answer is read as it says, a redirect is not
///   followed.
/// - PW13: the kept record across a restart; a damaged one is not trusted.
/// - PW14: the push address reaches the computer as `push_register`.
/// - PW15 (the Worker agent's update; Codex round 1, R3): a token Apple
///   called dead (410 `token_gone`) is withdrawn, Apple is asked again, and
///   nothing is registered until Apple's callback (the same bytes: after the
///   dead wait). More in PushRoundOneReproTests.
///
/// Not here (no unit test can see a release build): that a release build
/// never uses the laboratory's made-up token and that it says `production`;
/// `tools/release-check.sh` looks at the release product for both.
final class PushEnrollmentTests: XCTestCase {
    private static let service = PushService.parse(address: "https://push.example.workers.dev", environment: "sandbox")!
    private static let deviceToken = Data((0..<2).flatMap { _ in [0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45, 0x67, 0x89] as [UInt8] })
    private static let hex = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
    private static let otherToken = Data(repeating: 0x5A, count: 32)

    private var clock: DateClock!
    private var worker: FakeWorker!
    private var store: MemoryEnrollmentStore!
    private var sink: Sink!

    override func setUp() async throws {
        clock = DateClock()
        worker = FakeWorker()
        store = MemoryEnrollmentStore()
        sink = Sink()
    }

    private func enrollment(service: PushService = PushEnrollmentTests.service) -> PushEnrollment {
        let clock = self.clock!
        let sink = self.sink!
        return PushEnrollment(service: service, worker: worker, store: store, now: { clock.now }, publish: { sink.take($0) })
    }

    private func capability(_ days: Double = 60) -> PushWorkerAnswer {
        .enrolled(capability: "v1.20421.abcdef", expires: clock.now.addingTimeInterval(days * 86_400))
    }

    // MARK: PW1

    func testPushServiceIsOffUnlessTheConstantIsAPlainHTTPSAddress() throws {
        var checks = Checks()
        let refused: [(String, String)] = [
            ("", "sandbox"), ("   ", "production"), ("http://push.example.workers.dev", "sandbox"),
            ("ws://push.example", "sandbox"), ("https://", "sandbox"), ("push.example.workers.dev", "sandbox"),
            ("https://user:pw@push.example", "sandbox"), ("https://push.example/?a=b", "sandbox"),
            ("https://push.example/#x", "sandbox"), ("https://push.example", ""), ("https://push.example", "development"),
            ("https://push.example", "Production"),
        ]
        for (address, environment) in refused {
            checks.isNil(PushService.parse(address: address, environment: environment), "taken: \(address) \(environment)")
        }
        checks.isNil(PushService.from(info: nil), "no Info.plist: a service")
        checks.isNil(PushService.from(info: [PushService.environmentKey: "sandbox"]), "no address: a service")
        checks.isNil(PushService.from(info: [PushService.addressKey: "", PushService.environmentKey: "sandbox"]),
                     "the default (empty) constant: a service")
        checks.isNil(PushService.from(info: [PushService.addressKey: "$(BRIGLIA_PUSH_SERVICE)", PushService.environmentKey: "sandbox"]),
                     "an unexpanded setting: a service")
        let sandbox = PushService.from(info: [PushService.addressKey: "https://push.example.workers.dev/", PushService.environmentKey: "sandbox"])
        checks.equal(sandbox?.environment, "sandbox")
        checks.equal(sandbox?.endpoint("register").absoluteString, "https://push.example.workers.dev/register")
        let production = PushService.parse(address: " https://push.example.workers.dev/base ", environment: "production")
        checks.equal(production?.environment, "production")
        checks.equal(production?.endpoint("confirm").absoluteString, "https://push.example.workers.dev/base/confirm")
        try checks.done()
    }

    // MARK: PW2

    func testRegisterNonceConfirmOffersThePushAddress() async throws {
        var checks = Checks()
        worker.registerAnswers = [.accepted]
        worker.confirmAnswers = [capability()]
        let push = enrollment()
        await push.tokenArrived(Self.deviceToken)
        checks.equal(worker.registered.map(\.token), [Self.hex], "not registered once, as lowercase hex")
        checks.equal(worker.registered.map(\.environment), ["sandbox"], "not the configuration's environment")
        let waiting = await push.phase
        checks.equal(waiting, .awaitingNonce(since: clock.now), "not awaiting the nonce")
        checks.isNil(sink.last ?? nil, "offered before the capability")
        let took = await push.nonceArrived("n0nce-1")
        checks.isTrue(took, "the nonce gave nothing")
        checks.equal(worker.confirmed.map(\.nonce), ["n0nce-1"])
        checks.equal(worker.confirmed.map(\.token), [Self.hex])
        checks.equal(worker.confirmed.map(\.environment), ["sandbox"])
        let offered = sink.last ?? nil
        checks.equal(offered, PushToken(token: Self.hex, capability: "v1.20421.abcdef", environment: "sandbox",
                                         expires: clock.now.addingTimeInterval(60 * 86_400)), "not the push address")
        checks.equal(sink.count, 1, "offered more than once")
        checks.equal(store.record?.capability, "v1.20421.abcdef", "not kept")
        checks.equal(store.record?.token, Self.hex)
        // A token the Worker would refuse (under 64 or over 200 hex
        // characters) is not registered at all.
        let other = enrollment()
        let before = worker.registered.count
        await other.tokenArrived(Data(repeating: 0x11, count: 31))
        await other.tokenArrived(Data(repeating: 0x11, count: 101))
        checks.equal(worker.registered.count, before, "a token of the wrong length was registered")
        let counted = await other.counted
        checks.equal(counted["badToken"], 2, "a token of the wrong length was taken")
        // The same token at the next launch: nothing asked again.
        await push.tokenArrived(Self.deviceToken)
        checks.equal(worker.registered.count, 1, "registered again for the same token")
        try checks.done()
    }

    // MARK: PW3

    func testANonceTheWorkerRefusesGivesNothingAndRegistersAgainLater() async throws {
        var checks = Checks()
        worker.registerAnswers = [.accepted, .accepted]
        worker.confirmAnswers = [.badNonce]
        let push = enrollment()
        await push.tokenArrived(Self.deviceToken)
        let took = await push.nonceArrived("forged")
        checks.isFalse(took, "a refused nonce was taken")
        checks.isNil(sink.last ?? nil, "something was offered")
        checks.isNil(store.record, "something was kept")
        let phase = await push.phase
        checks.equal(phase, .waiting(until: clock.now.addingTimeInterval(60)), "not asked again after a minute")
        clock.pass(59)
        await push.tick()
        checks.equal(worker.registered.count, 1, "registered again too early")
        clock.pass(1)
        await push.tick()
        checks.equal(worker.registered.count, 2, "not registered again after the wait")
        try checks.done()
    }

    // MARK: PW4

    func testWorkerDownIsAskedAgainAfterOneThenFiveMinutes() async throws {
        var checks = Checks()
        worker.registerAnswers = [.unavailable, .unavailable, .refused(status: 429), .accepted]
        let push = enrollment()
        await push.tokenArrived(Self.deviceToken)
        var phase = await push.phase
        checks.equal(phase, .waiting(until: clock.now.addingTimeInterval(60)), "not one minute")
        clock.pass(60)
        await push.tick()
        phase = await push.phase
        checks.equal(phase, .waiting(until: clock.now.addingTimeInterval(300)), "not five minutes")
        clock.pass(300)
        await push.tick()
        phase = await push.phase
        checks.equal(phase, .waiting(until: clock.now.addingTimeInterval(1_800)), "not thirty minutes")
        clock.pass(1_800)
        await push.tick()
        phase = await push.phase
        checks.equal(phase, .awaitingNonce(since: clock.now), "not registered in the end")
        checks.equal(worker.registered.count, 4)
        checks.isNil(sink.last ?? nil, "something was offered")
        try checks.done()
    }

    // MARK: PW5

    func testANewTokenIsRegisteredAnewAndTheOldCapabilityIsWithdrawn() async throws {
        var checks = Checks()
        worker.registerAnswers = [.accepted, .accepted]
        worker.confirmAnswers = [capability(), .enrolled(capability: "v1.20421.new", expires: clock.now.addingTimeInterval(60 * 86_400))]
        let push = enrollment()
        await push.tokenArrived(Self.deviceToken)
        await push.nonceArrived("n1")
        checks.equal((sink.last ?? nil)?.token, Self.hex)
        await push.tokenArrived(Self.otherToken)
        let otherHex = String(repeating: "5a", count: 32)
        checks.equal(worker.registered.map(\.token), [Self.hex, otherHex], "the new token was not registered")
        checks.equal(sink.values.count, 2)
        checks.isTrue(sink.values.count == 2 && sink.values[1] == nil, "the old token's capability still offered")
        await push.nonceArrived("n2")
        checks.equal(sink.last ?? nil, PushToken(token: otherHex, capability: "v1.20421.new", environment: "sandbox",
                                                       expires: clock.now.addingTimeInterval(60 * 86_400)))
        checks.equal(store.record?.token, otherHex, "the new one not kept")
        try checks.done()
    }

    // MARK: PW6

    func testWhatComesBackForAnOldTokenIsDropped() async throws {
        var checks = Checks()
        worker.registerAnswers = [.accepted, .accepted]
        worker.confirmAnswers = [capability()]
        worker.holdConfirm = true
        let push = enrollment()
        await push.tokenArrived(Self.deviceToken)
        let confirming = Task { await push.nonceArrived("n1") }
        await checks.eventually("the confirmation is under way") { self.worker.confirmed.count == 1 }
        await push.tokenArrived(Self.otherToken)
        worker.release()
        let took = await confirming.value
        checks.isFalse(took, "the old token's answer was taken")
        checks.isTrue(sink.values.allSatisfy { $0 == nil }, "the old token's capability was offered")
        checks.isNil(store.record, "the old token's capability was kept")
        let phase = await push.phase
        checks.equal(phase, .awaitingNonce(since: clock.now), "the new token's registration was disturbed")
        try checks.done()
    }

    // MARK: PW7

    func testACapabilityIsRenewedTenDaysBeforeItsEndAndOfferedMeanwhile() async throws {
        var checks = Checks()
        store.record = PushEnrollmentRecord(service: Self.service.address.absoluteString, environment: "sandbox", token: Self.hex,
                                            capability: "v1.kept", expires: clock.now.addingTimeInterval(30 * 86_400))
        worker.registerAnswers = [.accepted]
        worker.confirmAnswers = [.enrolled(capability: "v1.renewed", expires: clock.now.addingTimeInterval(80 * 86_400))]
        let push = enrollment()
        await push.tokenArrived(Self.deviceToken)
        checks.equal((sink.last ?? nil)?.capability, "v1.kept", "the kept capability was not offered at once")
        checks.equal(worker.registered.count, 0, "registered while 30 days are left")
        clock.pass(19 * 86_400)
        await push.tick()
        checks.equal(worker.registered.count, 0, "registered while 11 days are left")
        clock.pass(86_400 + 1)
        await push.tick()
        checks.equal(worker.registered.count, 1, "not renewed with less than 10 days left")
        checks.equal((sink.last ?? nil)?.capability, "v1.kept", "withdrawn while it is being renewed")
        await push.nonceArrived("n")
        checks.equal((sink.last ?? nil)?.capability, "v1.renewed", "the renewed capability was not offered")
        checks.equal(store.record?.capability, "v1.renewed", "the renewed capability was not kept")
        try checks.done()
    }

    // MARK: PW8

    func testAnExpiredCapabilityIsNeverOffered() async throws {
        var checks = Checks()
        store.record = PushEnrollmentRecord(service: Self.service.address.absoluteString, environment: "sandbox", token: Self.hex,
                                            capability: "v1.old", expires: clock.now.addingTimeInterval(-1))
        worker.registerAnswers = [.unavailable, .unavailable]
        let push = enrollment()
        await push.tokenArrived(Self.deviceToken)
        checks.isTrue(sink.values.allSatisfy { $0 == nil }, "an expired capability was offered")
        checks.equal(worker.registered.count, 1, "not registered for a new one")
        // One offered, then its end passes while the Worker is down.
        store.record = PushEnrollmentRecord(service: Self.service.address.absoluteString, environment: "sandbox", token: Self.hex,
                                            capability: "v1.short", expires: clock.now.addingTimeInterval(2 * 86_400))
        let second = enrollment()
        let before = sink.count
        await second.tokenArrived(Self.deviceToken)
        checks.equal(sink.count, before + 1)
        checks.equal((sink.last ?? nil)?.capability, "v1.short")
        clock.pass(2 * 86_400)
        await second.tick()
        checks.isNil(sink.last ?? nil, "still offered at its expiry")
        let offered = await second.offered
        checks.isNil(offered)
        try checks.done()
    }

    // MARK: PW9

    func testAKeptCapabilityIsReusedOnlyForTheSameTokenWorkerAndEnvironment() async throws {
        var checks = Checks()
        let cases: [(String, PushEnrollmentRecord)] = [
            ("another environment", PushEnrollmentRecord(service: Self.service.address.absoluteString, environment: "production",
                                                         token: Self.hex, capability: "v1.p", expires: clock.now.addingTimeInterval(50 * 86_400))),
            ("another Worker", PushEnrollmentRecord(service: "https://other.example", environment: "sandbox",
                                                    token: Self.hex, capability: "v1.o", expires: clock.now.addingTimeInterval(50 * 86_400))),
            ("another token", PushEnrollmentRecord(service: Self.service.address.absoluteString, environment: "sandbox",
                                                   token: String(repeating: "5a", count: 32), capability: "v1.t",
                                                   expires: clock.now.addingTimeInterval(50 * 86_400))),
        ]
        for (what, record) in cases {
            store.record = record
            worker.registerAnswers = [.unavailable]
            let before = worker.registered.count
            let push = enrollment()
            await push.tokenArrived(Self.deviceToken)
            let offered = await push.offered
            checks.isNil(offered, "\(what): reused")
            checks.equal(worker.registered.count, before + 1, "\(what): not registered anew")
        }
        try checks.done()
    }

    // MARK: PW10

    func testANonceIsTakenOnlyWhileOneIsAwaited() async throws {
        var checks = Checks()
        worker.registerAnswers = [.unavailable, .accepted, .accepted]
        worker.confirmAnswers = [capability()]
        let push = enrollment()
        // Before any registration was taken (a push replayed, or a stranger's).
        var took = await push.nonceArrived("early")
        checks.isFalse(took, "a nonce taken without a token")
        await push.tokenArrived(Self.deviceToken)
        took = await push.nonceArrived("unasked")
        checks.isFalse(took, "a nonce taken while none was awaited")
        checks.equal(worker.confirmed.count, 0, "an unasked nonce was sent to the Worker")
        clock.pass(60)
        await push.tick()
        clock.pass(120)
        await push.tick()
        var phase = await push.phase
        checks.equal(phase, .waiting(until: clock.now.addingTimeInterval(300)), "the nonce awaited for ever")
        took = await push.nonceArrived("late")
        checks.isFalse(took, "a late nonce was taken")
        checks.equal(worker.confirmed.count, 0)
        clock.pass(300)
        await push.tick()
        phase = await push.phase
        checks.equal(phase, .awaitingNonce(since: clock.now))
        took = await push.nonceArrived(String(repeating: "x", count: 513))
        checks.isFalse(took, "an oversized nonce was taken")
        took = await push.nonceArrived("with space")
        checks.isFalse(took, "a nonce with a space was taken")
        took = await push.nonceArrived("plus+slash/")
        checks.isFalse(took, "a nonce that is not base64url was taken")
        checks.equal(worker.confirmed.count, 0, "a malformed nonce was sent to the Worker")
        took = await push.nonceArrived("on-time")
        checks.isTrue(took, "the awaited nonce was not taken")
        try checks.done()
    }

    // MARK: PW11

    func testACapabilityTheComputerWouldRefuseIsNotOffered() async throws {
        var checks = Checks()
        let bad: [(String, PushWorkerAnswer)] = [
            ("201 characters", .enrolled(capability: String(repeating: "c", count: 201), expires: clock.now.addingTimeInterval(86_400 * 60))),
            ("a space", .enrolled(capability: "v1.a b", expires: clock.now.addingTimeInterval(86_400 * 60))),
            ("not ASCII", .enrolled(capability: "v1.é", expires: clock.now.addingTimeInterval(86_400 * 60))),
            ("empty", .enrolled(capability: "", expires: clock.now.addingTimeInterval(86_400 * 60))),
            ("expired", .enrolled(capability: "v1.ok", expires: clock.now.addingTimeInterval(-1))),
            ("refused", .refused(status: 400)),
        ]
        for (what, answer) in bad {
            worker.registerAnswers = [.accepted]
            worker.confirmAnswers = [answer]
            let push = enrollment()
            await push.tokenArrived(Self.deviceToken)
            let took = await push.nonceArrived("n")
            checks.isFalse(took, "\(what): taken")
            let offered = await push.offered
            checks.isNil(offered, "\(what): offered")
            let phase = await push.phase
            checks.equal(phase, .waiting(until: clock.now.addingTimeInterval(60)), "\(what): not asked again later")
        }
        checks.isNil(store.record, "a refused capability was kept")
        checks.isTrue(sink.values.allSatisfy { $0 == nil }, "a refused capability reached the host")
        // Exactly 200 is the computer's limit, and taken.
        worker.registerAnswers = [.accepted]
        worker.confirmAnswers = [.enrolled(capability: String(repeating: "c", count: 200), expires: clock.now.addingTimeInterval(86_400 * 60))]
        let push = enrollment()
        await push.tokenArrived(Self.deviceToken)
        let took = await push.nonceArrived("n")
        checks.isTrue(took, "200 characters refused")
        try checks.done()
    }

    // MARK: PW12

    func testTheWorkerOverHTTPFollowsTheContract() async throws {
        var checks = Checks()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeWorkerProtocol.self]
        let http = URLSessionPushWorker(service: Self.service, configuration: configuration)
        FakeWorkerProtocol.reset()

        FakeWorkerProtocol.answers = [(202, Data())]
        var answer = await http.register(token: Self.hex, environment: "sandbox")
        checks.equal(answer, .accepted, "202 is not taken")
        var seen = FakeWorkerProtocol.seen.last
        checks.equal(seen?.method, "POST")
        checks.equal(seen?.url, "https://push.example.workers.dev/register")
        checks.equal(seen?.contentType, "application/json")
        checks.equal(seen?.body, ["token": Self.hex, "environment": "sandbox"], "not the contract's body")

        func error(_ code: String) -> Data { Data("{\"error\":\"\(code)\"}".utf8) }
        FakeWorkerProtocol.answers = [(500, error("internal")), (200, Data()), (429, error("rate_limited")),
                                      (410, error("token_gone")), (502, error("apple_failed")), (503, error("not_configured")),
                                      (413, error("too_large")), (415, error("json_only")),
                                      (502, error("deadline")), (503, error("rate_limiter_unavailable")), (400, error("bad_request")),
                                      (405, error("method_not_allowed"))]
        answer = await http.register(token: Self.hex, environment: "sandbox")
        checks.equal(answer, .unavailable, "500")
        answer = await http.register(token: Self.hex, environment: "sandbox")
        checks.equal(answer, .unavailable, "200 is not the contract's 202")
        answer = await http.register(token: Self.hex, environment: "sandbox")
        checks.equal(answer, .refused(status: 429), "429")
        answer = await http.register(token: Self.hex, environment: "sandbox")
        checks.equal(answer, .tokenGone, "410 token_gone")
        answer = await http.register(token: Self.hex, environment: "sandbox")
        checks.equal(answer, .unavailable, "502 apple_failed")
        answer = await http.register(token: Self.hex, environment: "sandbox")
        checks.equal(answer, .unavailable, "503 not_configured")
        answer = await http.register(token: Self.hex, environment: "sandbox")
        checks.equal(answer, .refused(status: 413), "413")
        answer = await http.register(token: Self.hex, environment: "sandbox")
        checks.equal(answer, .refused(status: 415), "415")
        answer = await http.register(token: Self.hex, environment: "sandbox")
        checks.equal(answer, .unavailable, "502 deadline")
        answer = await http.register(token: Self.hex, environment: "sandbox")
        checks.equal(answer, .unavailable, "503 rate_limiter_unavailable")
        answer = await http.register(token: Self.hex, environment: "sandbox")
        checks.equal(answer, .refused(status: 400), "400 bad_request")
        answer = await http.register(token: Self.hex, environment: "sandbox")
        checks.equal(answer, .refused(status: 405), "405")
        // A request over the Worker's 2048 bytes is not sent at all.
        let sent = FakeWorkerProtocol.seen.count
        FakeWorkerProtocol.answers = [(202, Data())]
        answer = await http.register(token: String(repeating: "a", count: 2100), environment: "sandbox")
        checks.equal(answer, .unavailable, "an oversized request")
        checks.equal(FakeWorkerProtocol.seen.count, sent, "an oversized request was sent")
        FakeWorkerProtocol.answers = []

        let body = Data(#"{"capability":"v1.20421.mac","expires":"2027-01-28T00:00:00Z"}"#.utf8)
        FakeWorkerProtocol.answers = [(200, body)]
        answer = await http.confirm(token: Self.hex, environment: "production", nonce: "abc")
        checks.equal(answer, .enrolled(capability: "v1.20421.mac", expires: Date(timeIntervalSince1970: 1_801_094_400)), "the capability")
        seen = FakeWorkerProtocol.seen.last
        checks.equal(seen?.url, "https://push.example.workers.dev/confirm")
        checks.equal(seen?.body, ["token": Self.hex, "environment": "production", "nonce": "abc"])

        FakeWorkerProtocol.answers = [(503, error("not_configured")), (503, error("rate_limiter_unavailable")), (502, error("deadline")), (500, error("internal"))]
        for code in ["503 not_configured", "503 rate_limiter_unavailable", "502 deadline", "500 internal"] {
            answer = await http.confirm(token: Self.hex, environment: "sandbox", nonce: "x")
            checks.equal(answer, .unavailable, "/confirm " + code)
        }
        FakeWorkerProtocol.answers = [
            (403, error("bad_nonce")), (400, Data()), (200, Data("not json".utf8)), (200, Data(#"{"capability":"v1"}"#.utf8)),
            (200, Data(#"{"capability":"v1","expires":"soon"}"#.utf8)), (200, Data(#"{"capability":"v1","expires":"2027-01-28"}"#.utf8)),
            (200, Data(#"{"capability":"v1","expires":"2027-01-28T00:00:00.250+01:00"}"#.utf8)),
        ]
        answer = await http.confirm(token: Self.hex, environment: "sandbox", nonce: "x")
        checks.equal(answer, .badNonce, "403")
        answer = await http.confirm(token: Self.hex, environment: "sandbox", nonce: "x")
        checks.equal(answer, .refused(status: 400), "400")
        answer = await http.confirm(token: Self.hex, environment: "sandbox", nonce: "x")
        checks.equal(answer, .unavailable, "not JSON")
        answer = await http.confirm(token: Self.hex, environment: "sandbox", nonce: "x")
        checks.equal(answer, .unavailable, "no expiry")
        answer = await http.confirm(token: Self.hex, environment: "sandbox", nonce: "x")
        checks.equal(answer, .unavailable, "an expiry that is no date")
        answer = await http.confirm(token: Self.hex, environment: "sandbox", nonce: "x")
        checks.equal(answer, .enrolled(capability: "v1", expires: Date(timeIntervalSince1970: 1_801_094_400)), "a plain date")
        answer = await http.confirm(token: Self.hex, environment: "sandbox", nonce: "x")
        checks.equal(answer, .enrolled(capability: "v1", expires: Date(timeIntervalSince1970: 1_801_090_800.25)), "fractions and an offset")

        // A redirect is not followed: the 3xx is the answer.
        FakeWorkerProtocol.answers = [(302, Data())]
        FakeWorkerProtocol.redirectTo = "https://elsewhere.example/register"
        let before = FakeWorkerProtocol.seen.count
        answer = await http.register(token: Self.hex, environment: "sandbox")
        checks.equal(answer, .unavailable, "a redirect")
        checks.equal(FakeWorkerProtocol.seen.count, before + 1, "the redirect was followed")
        checks.isFalse(FakeWorkerProtocol.seen.contains { $0.url.contains("elsewhere") }, "the redirect's target was asked")

        // No answer at all.
        FakeWorkerProtocol.redirectTo = nil
        FakeWorkerProtocol.answers = []
        answer = await http.register(token: Self.hex, environment: "sandbox")
        checks.equal(answer, .unavailable, "no answer")
        try checks.done()
    }

    // MARK: PW13

    func testTheKeptRecordSurvivesARestartAndADamagedOneIsNotTrusted() async throws {
        var checks = Checks()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("push-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = FilePushEnrollmentStore(directory: directory)
        checks.isTrue({ if case .absent = file.load() { return true }; return false }(), "not absent at first")
        let record = PushEnrollmentRecord(service: Self.service.address.absoluteString, environment: "sandbox", token: Self.hex,
                                          capability: "v1.kept", expires: Date(timeIntervalSince1970: 1_900_000_000))
        try file.save(record)
        let again = FilePushEnrollmentStore(directory: directory)
        checks.isTrue({ if case .value(let read) = again.load() { return read == record }; return false }(), "not read back as saved")
        let excluded = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        checks.equal(excluded, true, "the directory is backed up")
        try Data("{garbage".utf8).write(to: file.url)
        checks.isTrue({ if case .unreadable = again.load() { return true }; return false }(), "a damaged record is not unreadable")
        // A damaged record: registered anew, and the new one replaces it.
        let fileStore = again
        worker.registerAnswers = [.accepted]
        worker.confirmAnswers = [capability()]
        let clock = self.clock!
        let sink = self.sink!
        let push = PushEnrollment(service: Self.service, worker: worker, store: fileStore, now: { clock.now }, publish: { sink.take($0) })
        await push.tokenArrived(Self.deviceToken)
        checks.equal(worker.registered.count, 1, "not registered anew")
        await push.nonceArrived("n")
        checks.isTrue({ if case .value(let read) = fileStore.load() { return read.capability == "v1.20421.abcdef" }; return false }(),
                      "the new record did not replace the damaged one")
        try checks.done()
    }

    // MARK: PW14

    func testThePushAddressReachesTheComputer() async throws {
        var checks = Checks()
        let world = TestWorld(clock: ManualClock())
        let phone = TestPhone(world: world)
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await checks.eventually("paired and reconciled") { let s = await phone.snapshot; return s.phase == .paired && s.reconciled }
        worker.registerAnswers = [.accepted]
        worker.confirmAnswers = [capability()]
        let host = phone.host
        let clock = self.clock!
        let push = PushEnrollment(service: PushService.parse(address: "https://push.example", environment: "production")!, worker: worker,
                                  store: store, now: { clock.now }, publish: { token in Task { await host.setPushToken(token) } })
        await push.tokenArrived(Self.deviceToken)
        await push.nonceArrived("n")
        for _ in 0..<12 where world.pushRegistrations.isEmpty { await phone.pass(seconds: 1) }
        await checks.eventually("the computer has the registration") { world.pushRegistrations.count == 1 }
        let registration = world.pushRegistrations.first
        checks.equal(registration?.token, Self.hex)
        checks.equal(registration?.capability, "v1.20421.abcdef", "not the Worker's capability")
        checks.equal(registration?.environment, "production")
        await phone.host.stop()
        try checks.done()
    }
}

// MARK: PW15

extension PushEnrollmentTests {
    func testATokenAppleCallsDeadIsWithdrawnAndAppleAskedAgain() async throws {
        var checks = Checks()
        let clock = DateClock()
        let worker = FakeWorker()
        let store = MemoryEnrollmentStore()
        let sink = Sink()
        let asked = Sink()
        store.record = PushEnrollmentRecord(service: "https://push.example.workers.dev", environment: "sandbox",
                                            token: "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789", capability: "v1.kept",
                                            expires: clock.now.addingTimeInterval(5 * 86_400))
        worker.registerAnswers = [.tokenGone, .accepted]
        let push = PushEnrollment(service: PushService.parse(address: "https://push.example.workers.dev", environment: "sandbox")!,
                                  worker: worker, store: store, now: { clock.now }, publish: { sink.take($0) },
                                  tokenGone: { asked.take(nil) })
        await push.tokenArrived(Data((0..<2).flatMap { _ in [0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45, 0x67, 0x89] as [UInt8] }))
        // Offered (5 days left), renewed at once, and Apple calls it dead.
        checks.equal(worker.registered.count, 1)
        checks.equal(sink.values.count, 2, "not offered, then withdrawn")
        checks.isNil(sink.last ?? nil, "the dead token's capability is still offered")
        checks.equal(asked.count, 1, "Apple was not asked for a token again")
        // (Codex round 1, R3) nothing more until Apple's callback; the same
        // bytes again: registered after the first dead wait (one hour).
        var phase = await push.phase
        checks.equal(phase, .awaitingAppleToken, "not waiting for Apple's token")
        clock.pass(60)
        await push.tick()
        checks.equal(worker.registered.count, 1, "registered again without Apple's callback")
        await push.tokenArrived(Data((0..<2).flatMap { _ in [0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45, 0x67, 0x89] as [UInt8] }))
        phase = await push.phase
        checks.equal(phase, .waiting(until: clock.now.addingTimeInterval(3_600)), "the same bytes not held for the dead wait")
        clock.pass(3_600)
        await push.tick()
        checks.equal(worker.registered.count, 2, "not registered again after the dead wait")
        try checks.done()
    }
}

// MARK: Test doubles

/// The time, moved by hand.
final class DateClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return value }
    func pass(_ seconds: TimeInterval) { lock.lock(); value = value.addingTimeInterval(seconds); lock.unlock() }
}

/// What the enrollment handed on, in order.
final class Sink: @unchecked Sendable {
    private let lock = NSLock()
    private var taken: [PushToken?] = []
    func take(_ token: PushToken?) { lock.lock(); taken.append(token); lock.unlock() }
    var values: [PushToken?] { lock.lock(); defer { lock.unlock() }; return taken }
    var count: Int { values.count }
    /// nil: nothing handed on yet; .some(nil): none offered.
    var last: PushToken?? { values.last }
}

final class MemoryEnrollmentStore: PushEnrollmentStore, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: PushEnrollmentRecord?
    var record: PushEnrollmentRecord? {
        get { lock.lock(); defer { lock.unlock() }; return kept }
        set { lock.lock(); kept = newValue; lock.unlock() }
    }
    func load() -> Stored<PushEnrollmentRecord> { record.map { .value($0) } ?? .absent }
    func save(_ record: PushEnrollmentRecord) throws { self.record = record }
}

/// A Worker that answers what the test says, and remembers what it was asked.
final class FakeWorker: PushWorker, @unchecked Sendable {
    struct Registered { var token: String; var environment: String }
    struct Confirmed { var token: String; var environment: String; var nonce: String }
    private let lock = NSCondition()
    private var _registerAnswers: [PushWorkerAnswer] = []
    private var _confirmAnswers: [PushWorkerAnswer] = []
    private var _registered: [Registered] = []
    private var _confirmed: [Confirmed] = []
    private var held = false
    var holdConfirm: Bool { get { lock.lock(); defer { lock.unlock() }; return held } set { lock.lock(); held = newValue; lock.unlock() } }
    var registerAnswers: [PushWorkerAnswer] { get { locked { _registerAnswers } } set { locked { _registerAnswers = newValue } } }
    var confirmAnswers: [PushWorkerAnswer] { get { locked { _confirmAnswers } } set { locked { _confirmAnswers = newValue } } }
    var registered: [Registered] { locked { _registered } }
    var confirmed: [Confirmed] { locked { _confirmed } }

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    func release() { lock.lock(); held = false; lock.broadcast(); lock.unlock() }

    func register(token: String, environment: String) async -> PushWorkerAnswer {
        locked {
            _registered.append(Registered(token: token, environment: environment))
            return _registerAnswers.isEmpty ? .unavailable : _registerAnswers.removeFirst()
        }
    }

    func confirm(token: String, environment: String, nonce: String) async -> PushWorkerAnswer {
        let answer: PushWorkerAnswer = locked {
            _confirmed.append(Confirmed(token: token, environment: environment, nonce: nonce))
            return _confirmAnswers.isEmpty ? .unavailable : _confirmAnswers.removeFirst()
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                self.lock.lock()
                while self.held { self.lock.wait() }
                self.lock.unlock()
                done.resume()
            }
        }
        return answer
    }
}

/// The Worker over HTTP, inside the test process (`URLProtocol`): nothing
/// leaves it.
final class FakeWorkerProtocol: URLProtocol {
    struct Seen { var method: String; var url: String; var contentType: String?; var body: [String: String]? }
    private static let lock = NSLock()
    private static var _answers: [(Int, Data)] = []
    private static var _seen: [Seen] = []
    private static var _redirect: String?
    static var answers: [(Int, Data)] { get { lock.lock(); defer { lock.unlock() }; return _answers } set { lock.lock(); _answers = newValue; lock.unlock() } }
    static var seen: [Seen] { lock.lock(); defer { lock.unlock() }; return _seen }
    static var redirectTo: String? { get { lock.lock(); defer { lock.unlock() }; return _redirect } set { lock.lock(); _redirect = newValue; lock.unlock() } }
    static func reset() { lock.lock(); _answers = []; _seen = []; _redirect = nil; lock.unlock() }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var bodyData = request.httpBody
        if bodyData == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            stream.close()
            bodyData = data
        }
        let body = bodyData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }
        let next: (Int, Data)? = Self.lock.withLock {
            Self._seen.append(Seen(method: request.httpMethod ?? "", url: request.url?.absoluteString ?? "",
                              contentType: request.value(forHTTPHeaderField: "Content-Type"), body: body))
            return Self._answers.isEmpty ? nil : Self._answers.removeFirst()
        }
        guard let (status, data) = next, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        if (300..<400).contains(status), let target = Self.redirectTo, let targetURL = URL(string: target) {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Location": target])!
            var redirected = request
            redirected.url = targetURL
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
