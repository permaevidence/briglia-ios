import BrigliaLink
import XCTest

#if OLDCODE_SYNC
// The old-code run (`-D OLDCODE_SYNC`, the product of `9dd7960` with its
// engine `2ad57185`): these calls did not exist there. They do nothing, so
// each check fails on what the computer saw, not on a missing name.
struct PushToken: Sendable, Equatable {
    var token: String
    var capability: String
    var environment: String
    static func laboratory(_ token: String) -> PushToken { PushToken(token: token, capability: "lab-capability", environment: "sandbox") }
}
extension PhoneHost {
    func inFront() {}
    func background() {}
    func setPushToken(_ token: PushToken?) {}
}
#endif

/// The engine-sync slice (the CLI's S11 at `9ed790d5`, plan §4.5 and §7.1),
/// what the phone does about it:
///
/// - ES1 to ES4: a relay change announced by the computer is adopted when
///   its entry is stored (never before), the connections follow it, the
///   session opened on the new set carries the acknowledgement, a restart
///   dials the adopted set, and a set this build may not dial is not dialled.
/// - ES5, ES6: presence (`active`, `background`) is said once in every
///   session, and when the app goes behind.
/// - ES7 to ES11: the push registration (simulator only: a made-up token) is
///   sent once per pairing and run, asked again after the computer could not
///   save it, not repeated after a refusal, settled from the link's file when
///   its own save was not known, and not sent at all without a token.
///
/// The observations that decide the old-code run are the computer's (the
/// test peer's: what it heard, on which relay) or the relays' (connections
/// per relay), so that the old code fails on what it did, not on a name it
/// lacks. (Codex round 1, note) Some checks also assert the phone's own
/// state (`snapshot.push`, `presenceSaid`, `relaysAdopted`): planted bugs S7
/// and S8 are caught on those, not on a duplicate the computer saw.
final class EngineSyncTests: XCTestCase {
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

    private func pair(_ checks: inout Checks) async throws {
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await checks.eventually("paired and reconciled") { let s = await self.phone.snapshot; return s.phase == .paired && s.reconciled }
    }

    /// Time passes until the condition holds (the host opens a new session
    /// at most every five seconds of its clock).
    private func passUntil(_ what: String, _ checks: inout Checks, seconds: Double = 6, times: Int = 12, _ condition: () async -> Bool) async {
        for _ in 0..<times {
            if await condition() { return }
            await phone.pass(seconds: seconds)
        }
        await checks.eventually(what, condition)
    }

    private var problems: [String] { phone.recorder.problems }

    // MARK: Relays

    /// ES1. The computer announces a new set (it dials the old one and the
    /// new one meanwhile). The phone stores the entry as nothing shown,
    /// acknowledges it, adopts the set, ends its old connections, opens the
    /// new ones, and a text then reaches the computer over the new relay
    /// alone.
    func testES1RelayChangeIsAdoptedAndTheConnectionsFollow() async throws {
        var checks = Checks()
        try await pair(&checks)
        checks.equal(world.secondEverOpened, 0, "the second relay was dialled before any change")
        world.openSecondRelay()
        try world.announceRelays([TestWorld.secondAddress], version: 2)
        await passUntil("the phone is on the new relay and not on the old one", &checks) {
            self.world.secondConnections > 0 && self.world.firstConnections == 0
        }
        await passUntil("a session on the new relay", &checks) { await self.phone.snapshot.reconciled }
        await checks.eventually("the computer has the acknowledgement of the relays entry") { (self.world.device?.acknowledged ?? 0) >= 1 }
        let rows = await phone.rows
        checks.isTrue(rows.contains { $0.kind == .control && $0.text.contains("\"relays\"") }, "the relays entry is not stored as a control row")
        checks.isTrue(rows.allSatisfy { $0.kind != .text }, "the relays entry was shown as a message")
        world.leaveFirstRelay()
        world.act { _, assistant, _ in assistant.echo = true }
        _ = try await phone.host.say("over the new relay")
        await passUntil("the text reaches the computer over the new relay", &checks, seconds: 1) { self.world.texts == ["over the new relay"] }
        await passUntil("the answer comes back over the new relay", &checks, seconds: 1) {
            await self.phone.rows.contains { $0.direction == .incoming && $0.text == "Echo: over the new relay" }
        }
        #if !OLDCODE_SYNC
        let adopted = await phone.snapshot.relaysAdopted
        checks.equal(adopted, 1, "the adoption is not counted once")
        #endif
        checks.isTrue(problems.isEmpty, "problems: \(problems)")
        try checks.done()
    }

    /// ES2. The entry cannot be stored in the chat (every try, for a while):
    /// it is not acknowledged and the set is not adopted (no connection to
    /// the new relay while the entry is not stored); once the chat takes it
    /// again, the entry comes again and is adopted then.
    func testES2RelaySetIsNotAdoptedBeforeItsEntryIsStored() async throws {
        var checks = Checks()
        try await pair(&checks)
        world.openSecondRelay()
        // The chat refuses every add while the test looks (the entry comes
        // again at every new session and is refused again), then takes them.
        phone.chat.failNextAdds(1_000)
        try world.announceRelays([TestWorld.secondAddress], version: 2)
        await checks.eventually("the failed store is reported") { self.problems.contains("an entry could not be stored") }
        for _ in 0..<4 { await phone.pass(seconds: 6) }
        world.settle()
        checks.equal(world.secondEverOpened, 0, "the set was dialled although its entry was not stored")
        checks.equal(world.device?.acknowledged ?? -1, 0, "an entry that was not stored was acknowledged")
        phone.chat.failNextAdds(0)
        await passUntil("the entry comes again, is stored and the set adopted", &checks) {
            self.world.secondConnections > 0 && self.world.firstConnections == 0
        }
        try checks.done()
    }

    /// ES3. After a restart the phone dials the set its file adopted, not the
    /// pairing code's.
    func testES3AdoptedRelaySetIsDialledAfterARestart() async throws {
        var checks = Checks()
        try await pair(&checks)
        world.openSecondRelay()
        try world.announceRelays([TestWorld.secondAddress], version: 2)
        await passUntil("adopted", &checks) { self.world.secondConnections > 0 && self.world.firstConnections == 0 }
        let firstBefore = world.everOpened - world.secondEverOpened
        await phone.restart()
        await passUntil("after the restart the phone is on the new relay", &checks) {
            let reconciled = await self.phone.snapshot.reconciled
            return self.world.secondConnections > 0 && reconciled
        }
        checks.equal(world.everOpened - world.secondEverOpened, firstBefore, "after the restart the phone dialled the old relay again")
        try checks.done()
    }

    /// ES4. A set this build may not dial (a plain `ws` address that is not
    /// loopback) is adopted by the link (its file is the computer's word) and
    /// not dialled: no connection anywhere, and it is said.
    func testES4AdoptedSetThisBuildMayNotDialIsNotDialled() async throws {
        var checks = Checks()
        try await pair(&checks)
        try world.announceRelays(["ws://10.0.0.7:7447"], version: 2)
        await passUntil("the old connection ends", &checks, seconds: 1) { self.world.firstConnections == 0 }
        let opened = world.everOpened
        for _ in 0..<4 { await phone.pass(seconds: 6) }
        checks.equal(world.everOpened, opened, "a connection was opened after the adoption of a set this build may not dial")
        checks.isTrue(problems.contains("a relay of the pairing cannot be dialled"), "the set that cannot be dialled is not said: \(problems)")
        try checks.done()
    }

    // MARK: Presence

    /// ES5. The app in front is said once in the session; going behind is
    /// said at once; a new session says it again (the computer keeps it in
    /// memory only); coming back to the front is said.
    func testES5PresenceIsSaidOncePerSessionAndOnEveryChange() async throws {
        var checks = Checks()
        try await pair(&checks)
        await phone.host.inFront()
        await passUntil("active is said", &checks, seconds: 1) { self.world.presenceHeard == ["active"] }
        for _ in 0..<3 { await phone.pass(seconds: 6) }
        checks.equal(world.presenceHeard, ["active"], "active was said more than once in one session")
        await phone.host.background()
        await passUntil("background is said", &checks, seconds: 1) { self.world.presenceHeard == ["active", "background"] }
        world.dropConnections()
        await passUntil("a new session says it again", &checks) { self.world.presenceHeard == ["active", "background", "background"] }
        await phone.host.foreground()
        await passUntil("the front is said", &checks, seconds: 1) { self.world.presenceHeard.last == "active" }
        #if !OLDCODE_SYNC
        await checks.eventually("the snapshot says what this session was told") { await self.phone.snapshot.presenceSaid == "active" }
        #endif
        try checks.done()
    }

    /// ES6. Nothing is said without a session: before the pairing, and while
    /// no relay can be reached.
    func testES6PresenceIsNotSaidWithoutASession() async throws {
        var checks = Checks()
        await phone.host.start()
        await phone.host.inFront()
        await phone.pass(seconds: 1)
        try await phone.host.pair(payload: try world.offer())
        await checks.eventually("paired and reconciled") { let s = await self.phone.snapshot; return s.phase == .paired && s.reconciled }
        await passUntil("active is said once the session is open", &checks, seconds: 1) { self.world.presenceHeard == ["active"] }
        world.setOffline(true)
        world.dropConnections()
        await phone.host.background()
        for _ in 0..<3 { await phone.pass(seconds: 6) }
        checks.equal(world.presenceHeard, ["active"], "presence was said without a connection")
        world.setOffline(false)
        await passUntil("said once the session is open again", &checks) { self.world.presenceHeard == ["active", "background"] }
        try checks.done()
    }

    // MARK: Push registration (simulator only: made-up tokens)

    private static let token = PushToken.laboratory("00ff00ff00ff00ff")

    /// ES7. Registered once with the pairing (token, capability and
    /// environment as given); not again while the run goes on, also over a
    /// new session; once more after the app starts again (memory only, as an
    /// app sends its token at every launch).
    func testES7PushRegistrationIsSentOncePerPairingAndRun() async throws {
        var checks = Checks()
        await phone.host.start()
        await phone.host.setPushToken(Self.token)
        try await phone.host.pair(payload: try world.offer())
        await checks.eventually("paired and reconciled") { let s = await self.phone.snapshot; return s.phase == .paired && s.reconciled }
        await passUntil("the computer has the registration", &checks, seconds: 1) { self.world.pushRegistrations.count == 1 }
        let first = world.pushRegistrations.first
        checks.equal(first?.token, Self.token.token, "another token was registered")
        checks.equal(first?.capability, Self.token.capability, "another capability was registered")
        checks.equal(first?.environment, "sandbox", "another environment was registered")
        checks.equal(first?.device, world.device?.key.hex, "registered for another phone")
        #if !OLDCODE_SYNC
        await passUntil("the answer is taken", &checks, seconds: 1) { await self.phone.snapshot.push == "registered" }
        #endif
        world.dropConnections()
        for _ in 0..<4 { await phone.pass(seconds: 6) }
        await checks.eventually("a new session") { await self.phone.snapshot.reconciled }
        checks.equal(world.pushRegistrations.count, 1, "registered again in the same run")
        await phone.restart()
        await phone.host.setPushToken(Self.token)
        await passUntil("registered once more after a restart", &checks, seconds: 1) { self.world.pushRegistrations.count == 2 }
        for _ in 0..<3 { await phone.pass(seconds: 6) }
        checks.equal(world.pushRegistrations.count, 2, "registered more than once after the restart")
        try checks.done()
    }

    /// ES8. The computer could not save it (`storage`): asked again after the
    /// wait (a minute), and only then.
    func testES8PushRegistrationTheComputerCouldNotSaveIsAskedAgainLater() async throws {
        var checks = Checks()
        world.setPushAnswer(ok: false, code: "storage")
        await phone.host.start()
        await phone.host.setPushToken(Self.token)
        try await phone.host.pair(payload: try world.offer())
        await checks.eventually("paired and reconciled") { let s = await self.phone.snapshot; return s.phase == .paired && s.reconciled }
        await passUntil("the first registration", &checks, seconds: 1) { self.world.pushRegistrations.count == 1 }
        world.setPushAnswer(ok: true, code: "ok")
        for _ in 0..<5 { await phone.pass(seconds: 6) }
        checks.equal(world.pushRegistrations.count, 1, "asked again before the wait")
        await passUntil("asked again after the wait", &checks, seconds: 10) { self.world.pushRegistrations.count == 2 }
        for _ in 0..<4 { await phone.pass(seconds: 120) }
        checks.equal(world.pushRegistrations.count, 2, "asked again after the computer saved it")
        try checks.done()
    }

    /// ES9. A refusal (here an older computer's `unsupported`) is not asked
    /// again in this run.
    func testES9RefusedPushRegistrationIsNotRepeated() async throws {
        var checks = Checks()
        world.setPushAnswer(ok: false, code: "unsupported")
        await phone.host.start()
        await phone.host.setPushToken(Self.token)
        try await phone.host.pair(payload: try world.offer())
        await checks.eventually("paired and reconciled") { let s = await self.phone.snapshot; return s.phase == .paired && s.reconciled }
        await passUntil("the registration", &checks, seconds: 1) { self.world.pushRegistrations.count == 1 }
        for _ in 0..<6 { await phone.pass(seconds: 600) }
        checks.equal(world.pushRegistrations.count, 1, "a refused registration was asked again")
        #if !OLDCODE_SYNC
        let word = await phone.snapshot.push
        checks.equal(word, "refused:unsupported", "the refusal is not kept")
        #endif
        try checks.done()
    }

    /// ES10. The save of the registration reported a failure after it was
    /// written, and the link's file could not be read back: not known. When
    /// the file can be read again it holds the request, so it is on its way:
    /// it is not asked again (the computer gets it once).
    func testES10PushRegistrationWhoseSaveWasNotKnownIsSettledFromTheFile() async throws {
        var checks = Checks()
        try await pair(&checks)
        for _ in 0..<2 { await phone.pass(seconds: 6) }
        phone.disk.failNextSaves(1, afterWriting: true, thenUnreadable: true)
        await phone.host.setPushToken(Self.token)
        #if !OLDCODE_SYNC
        // The precondition: the failed save was the registration's, and its
        // outcome is not known (else this check proves nothing).
        let word = await phone.snapshot.push
        checks.equal(word, "unsure", "the failed save was not the registration's, or it is taken as known")
        #endif
        await phone.pass(seconds: 1)
        phone.disk.setUnreadable(false)
        await passUntil("the computer has the registration", &checks) { self.world.pushRegistrations.count >= 1 }
        for _ in 0..<4 { await phone.pass(seconds: 60) }
        // (Long passes of the clock end the test world's sessions: a second
        // registration would wait in the link's file. One more session, so
        // that it would reach the computer.)
        await passUntil("a session after the long wait", &checks) { await self.phone.snapshot.reconciled }
        for _ in 0..<3 { await phone.pass(seconds: 6) }
        checks.equal(world.pushRegistrations.count, 1, "a registration whose save was not known was asked again (\(world.pushRegistrations.count))")
        #if !OLDCODE_SYNC
        let settled = await phone.snapshot.push
        checks.equal(settled, "registered", "the registration whose save was not known is not settled by the computer's answer")
        #endif
        try checks.done()
    }

    /// ES11 (control: passes on the old code too). No token, no registration.
    func testES11NoPushRegistrationWithoutAToken() async throws {
        var checks = Checks()
        try await pair(&checks)
        for _ in 0..<4 { await phone.pass(seconds: 6) }
        checks.equal(world.pushRegistrations.count, 0, "a registration without a token")
        checks.isFalse(world.act { _, assistant, _ in assistant.requests.contains { $0.type == .pushRegister } }, "a push_register was sent")
        try checks.done()
    }
}
