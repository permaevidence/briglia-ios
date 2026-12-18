import BrigliaLink
import XCTest

/// Codex's review of the app's fourth slice, round 1 (2026-11-26, at
/// `9d41b2d`): the findings a test can reach at the link layer.
final class SliceFourRoundOneTests: XCTestCase {
    private var world: TestWorld!
    private var phone: TestPhone!
    static let address = "http://localhost:1455/auth/callback?code=CANARYKEY-fake-code&state=s1"

    override func setUp() async throws {
        world = TestWorld(clock: ManualClock())
        phone = TestPhone(world: world, realFiles: true)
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

    /// S4R1-1 (R1, its second part). The address a sign-in ended on is not a
    /// key: not even four characters of it reach the book or the reports.
    func testSignInAddressLeavesNoCharactersInTheBook() async throws {
        try await paired()
        let tag = UUID()
        let scope = await phone.snapshot.scope
        let asked = await phone.host.ask(
            .provider(ProviderAsk(kind: .signIn(action: "finish", attempt: "a1", login: nil))),
            secret: PhoneSecret(Self.address), tag: tag, scope: scope)
        XCTAssertTrue(asked)
        let record = await phone.snapshot.remote.records.first { $0.tag == tag }
        guard case .provider(let ask)? = record?.ask else { return XCTFail("no record") }
        XCTAssertNil(ask.lastFour, "four characters of the sign-in address are in the book: \(ask.lastFour ?? "")")
        XCTAssertTrue(ask.keyed)
    }

    /// S4R1-5 (R5). A request with a secret that the phone let expire is
    /// "not known"; the computer's later answer for it settles it.
    func testLateAnswerSettlesAnExpiredRequest() throws {
        var desk = RemoteDesk()
        desk.turn(to: ChatScope(assistant: "aa", device: "bb", wipe: 0))
        desk.asked(.provider(ProviderAsk(kind: .keyAdd(provider: "openrouter", model: nil), keyed: true)), id: "k1", tag: UUID(), now: 0, sent: true)
        XCTAssertTrue(desk.took(outcome: "k1", state: "expired", ok: nil, code: nil))
        XCTAssertEqual(desk.records.first?.phase, .notKnown)
        let late = try ControlMessage(.providerResult, [.init("id", .string("k1")), .init("ok", .bool(true)), .init("code", .string("applied"))])
        XCTAssertTrue(desk.took(result: late), "the computer's answer did not settle the expired request")
        XCTAssertEqual(desk.records.first?.phase, .done(ok: true, code: "applied", lines: []))
    }

    /// S4R1-6 (R6). Editing a server that uses the Responses API without
    /// typing its key again is a request the computer takes (its saved key
    /// for the unchanged address is the effective one).
    func testResponsesServerEditWithoutANewKeyIsSent() {
        let edit = ProviderAsk(kind: .serverSave(
            server: "s1", basis: ProviderAsk.ServerBasis(address: "http://192.168.1.2/v1", revision: "r1"),
            name: "Renamed", address: "http://192.168.1.2/v1", model: "m", responses: true))
        XCTAssertNotNil(edit.message(id: "e1", secret: nil), "an edit of a Responses server without a new key was refused")
        // A new server that would use Responses without a key is still refused.
        let fresh = ProviderAsk(kind: .serverSave(server: nil, basis: nil, name: "Box", address: "http://a/v1", model: "m", responses: true))
        XCTAssertNil(fresh.message(id: "e2", secret: nil))
    }

    /// S4R1-2 (R2). A request with a key that is waiting for its answer is
    /// not handed to a relay again while no session is open, although a
    /// relay is up and BrigliaLink resends it on its own schedule; once a
    /// session is open again it is sent and answered.
    func testSecretRequestLeavesOnlyWithASession() async throws {
        try await paired()
        world.act { _, assistant, _ in assistant.answerRequests = false }
        let tag = UUID()
        let scope = await phone.snapshot.scope
        let asked = await phone.host.ask(
            .provider(ProviderAsk(kind: .keyAdd(provider: "openrouter", model: nil))),
            secret: PhoneSecret("sk-or-v1-CANARYKEY-0000-fake-key-WXYZ"), tag: tag, scope: scope)
        XCTAssertTrue(asked)
        await until("the computer heard it once") {
            await self.phone.pass(seconds: 1)
            return self.world.act { _, assistant, _ in assistant.requests.filter { $0.type == .keyAdd }.count } == 1
        }
        // The session ends; the relays come back; the computer answers no
        // new session (it hears, and takes nothing).
        world.act { _, assistant, _ in assistant.deaf = true }
        world.dropConnections()
        await until("a relay is up and no session is open") {
            await self.phone.pass(seconds: 1)
            let snapshot = await self.phone.snapshot
            return snapshot.relaysUp > 0 && !snapshot.reconciled
        }
        // Long enough for BrigliaLink to resend it several times.
        for _ in 0..<60 { await phone.pass(seconds: 2) }
        let snapshot = await phone.snapshot
        XCTAssertTrue(snapshot.relaysUp > 0 && !snapshot.reconciled, "the test lost its condition")
        let heard = world.act { _, assistant, _ in assistant.heardWhileDeaf }
        XCTAssertFalse(heard.contains("key_add"), "the key request left the phone while no session was open: \(heard)")
        XCTAssertGreaterThan(snapshot.counted["secretHeldBack"] ?? 0, 0, "BrigliaLink did not resend it in the test's time")
        // A session again: it is sent and answered (the computer answers
        // the request it held from the first sending).
        world.act { _, assistant, _ in
            assistant.deaf = false
            assistant.answerRequests = true
        }
        await until("a session is open again", timeout: 30) {
            await self.phone.pass(seconds: 5)
            return await self.phone.snapshot.reconciled
        }
        world.act { _, assistant, now in assistant.answerHeldRequests(now: now) }
        await until("answered after the session is open again", timeout: 30) {
            await self.phone.pass(seconds: 2)
            return await self.phone.snapshot.remote.records.first { $0.tag == tag }.map { $0.phase != .waiting } ?? false
        }
    }

    /// S4R1-1b (R1, its first part). A request whose key is also typed into
    /// another field is refused at the front: no tag, nothing of it kept, so
    /// nothing can title it on the screen.
    func testKeyInAnotherFieldIsNeverKept() async throws {
        let hop = ManualHop()
        let front = phone.front(hop)
        try await paired()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            front.onHost { _ in continuation.resume() }
        }
        hop.run()
        XCTAssertEqual(front.snapshot.phase, .paired)
        let key = "sk-lab-CANARYKEY-fake-0000-WXYZ"
        let ask = ProviderAsk(kind: .serverSave(server: nil, basis: nil, name: "box " + key, address: "http://192.168.1.2/v1", model: "m", responses: false))
        XCTAssertFalse(ask.admits(PhoneSecret(key)))
        XCTAssertNil(front.ask(.provider(ask), secret: PhoneSecret(key)), "a request with the key in its name was taken")
        await phone.pass(seconds: 2)
        hop.run()
        let records = await phone.snapshot.remote.records
        XCTAssertFalse(String(describing: records).contains("CANARYKEY"), "the key is in the book")
        XCTAssertTrue(front.remote?.records.isEmpty ?? true)
        XCTAssertFalse(front.wasNotAsked(UUID()))
    }

    /// S4R1-2b (R2, the hub). A request with a key handed to the hub while a
    /// session was open, and not yet published when the connections drop,
    /// is withdrawn with the session: it does not leave once the relays are
    /// back and no session is open.
    func testQueuedSecretIsWithdrawnWhenTheSessionEnds() async throws {
        try await paired()
        // The computer answers nothing new from here (a session included).
        world.act { _, assistant, _ in assistant.deaf = true }
        world.loseSends(true)
        let tag = UUID()
        let scope = await phone.snapshot.scope
        let asked = await phone.host.ask(
            .provider(ProviderAsk(kind: .keyAdd(provider: "openrouter", model: nil))),
            secret: PhoneSecret("sk-or-v1-CANARYKEY-0000-fake-key-WXYZ"), tag: tag, scope: scope)
        XCTAssertTrue(asked)
        // The hub hands it to the relays, which never have it (no OK): it
        // keeps it, to publish again when a relay is back.
        for _ in 0..<3 { await phone.pass(seconds: 1) }
        let waiting = await phone.snapshot.waitingPublishes
        world.loseSends(false)
        world.dropConnections()
        await until("a relay is up and no session is open") {
            await self.phone.pass(seconds: 1)
            let snapshot = await self.phone.snapshot
            return snapshot.relaysUp > 0 && !snapshot.reconciled
        }
        for _ in 0..<10 { await phone.pass(seconds: 1) }
        let heard = world.act { _, assistant, _ in assistant.heardWhileDeaf }
        XCTAssertGreaterThan(waiting, 0, "the request was not waiting in the hub when the connections dropped (the test proves nothing)")
        XCTAssertFalse(heard.contains("key_add"), "the request the hub held left after the session ended: \(heard)")
    }
}
