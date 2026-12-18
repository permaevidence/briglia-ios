import BrigliaLink
import XCTest

/// Engine-sync slice, Codex round 1: the
/// reproductions of R1 and R2, run first on the earlier revision.
///
/// R1: the save that adopts a relay set (`stored(through:)`) writes the new
/// document and then reports a failure, the file readable. The link reloads
/// the adopted set and returns no `relaysChanged`; the host keeps its hub on
/// the old relay. ES12 is the case; ES12b (the save fails before writing)
/// and ES12c (it fails after writing and the file cannot be read back) are
/// the other two recovery paths.
///
/// ES13 and ES14: the comparison never redials an unchanged set (canonical
/// form), and an unreadable file makes no redial. (R2's replay half was not
/// reproduced in three test shapes; see the round-2 request.)
final class EngineSyncRoundOneTests: XCTestCase {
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

    private func passUntil(_ what: String, _ checks: inout Checks, seconds: Double = 6, times: Int = 12, _ condition: () async -> Bool) async {
        for _ in 0..<times {
            if await condition() { return }
            await phone.pass(seconds: seconds)
        }
        await checks.eventually(what, condition)
    }

    /// The link's file names the second relay and did not before: the save
    /// that adopts the set.
    private static func adopts(_ before: [UInt8]?, _ after: [UInt8]) -> Bool {
        let port = String(TestWorld.secondPort)
        let had = before.map { String(decoding: $0, as: UTF8.self).contains(port) } ?? false
        return !had && String(decoding: after, as: UTF8.self).contains(port)
    }

    /// The common tail: the phone is on the new relay alone, the computer has
    /// the acknowledgement, and with the computer gone from the old relay a
    /// text reaches it and is answered.
    private func movedAndWorking(_ checks: inout Checks) async throws {
        await passUntil("the phone is on the new relay and not on the old one", &checks) {
            self.world.secondConnections > 0 && self.world.firstConnections == 0
        }
        await passUntil("a session on the new relay", &checks) { await self.phone.snapshot.reconciled }
        await checks.eventually("the computer has the acknowledgement of the relays entry") { (self.world.device?.acknowledged ?? 0) >= 1 }
        world.leaveFirstRelay()
        world.act { _, assistant, _ in assistant.echo = true }
        _ = try await phone.host.say("after the relay change")
        await passUntil("the text reaches the computer over the new relay", &checks, seconds: 1) { self.world.texts == ["after the relay change"] }
        await passUntil("the answer comes back over the new relay", &checks, seconds: 1) {
            await self.phone.rows.contains { $0.direction == .incoming && $0.text == "Echo: after the relay change" }
        }
    }

    /// ES12 (R1). The adopting save is on the disk and reported failed, the
    /// file readable.
    func testES12AdoptionWhoseSaveReportedAFailureStillMovesTheConnections() async throws {
        var checks = Checks()
        try await pair(&checks)
        world.openSecondRelay()
        phone.disk.failSavesAfterWriting(where: EngineSyncRoundOneTests.adopts)
        try world.announceRelays([TestWorld.secondAddress], version: 2)
        await checks.eventually("the adopting save was made (and reported failed)") {
            String(decoding: self.phone.disk.bytes(.app) ?? [], as: UTF8.self).contains(String(TestWorld.secondPort))
        }
        phone.disk.failSavesAfterWriting(where: nil)
        try await movedAndWorking(&checks)
        try checks.done()
    }

    /// ES12b (control). The adopting save fails before writing: the link keeps
    /// the old file and its announced set, the acknowledgement is written
    /// again later, and adopts it then.
    func testES12bAdoptionWhoseSaveFailedBeforeWritingIsAdoptedOnTheRetry() async throws {
        var checks = Checks()
        try await pair(&checks)
        world.openSecondRelay()
        phone.disk.failSaves(where: EngineSyncRoundOneTests.adopts)
        try world.announceRelays([TestWorld.secondAddress], version: 2)
        for _ in 0..<2 { await phone.pass(seconds: 1) }
        checks.equal(world.secondEverOpened, 0, "the set was dialled although its save failed before writing")
        phone.disk.failSaves(where: nil)
        try await movedAndWorking(&checks)
        try checks.done()
    }

    /// ES12c (control). The adopting save writes and fails, and the file
    /// cannot be read back: the host suspends, and when the file can be read
    /// it dials the set the file names.
    func testES12cAdoptionWhoseSaveFailedUnreadableIsDialledAfterRecovery() async throws {
        var checks = Checks()
        try await pair(&checks)
        world.openSecondRelay()
        phone.disk.failNextSaves(1, afterWriting: true, thenUnreadable: true)
        try world.announceRelays([TestWorld.secondAddress], version: 2)
        await checks.eventually("the host stopped knowing its file") { await self.phone.snapshot.indeterminate }
        phone.disk.setUnreadable(false)
        try await movedAndWorking(&checks)
        try checks.done()
    }

    /// ES13. An unchanged set never makes a new connection: upkeep after
    /// upkeep, and when the computer announces the same relay spelled
    /// differently. (A pairing code stores its relays in canonical form,
    /// `ws://127.0.0.1:7447/`; an adopted set is stored as the computer wrote
    /// it, here `ws://127.0.0.1:7447`: one canonical address, two spellings.)
    func testES13UnchangedRelaySetNeverRedials() async throws {
        var checks = Checks()
        try await pair(&checks)
        world.settle()
        let opened = world.everOpened
        checks.equal(world.connections, 1, "not one connection per relay after pairing")
        for _ in 0..<10 { await phone.pass(seconds: 6) }
        world.settle()
        checks.equal(world.everOpened, opened, "upkeep with an unchanged set made a new connection")
        try world.announceRelays([TestWorld.address], version: 2)
        #if !OLDCODE_SYNC
        await passUntil("the same set, spelled differently, is adopted", &checks, seconds: 1) { await self.phone.snapshot.relaysAdopted == 1 }
        #endif
        for _ in 0..<4 { await phone.pass(seconds: 6) }
        world.settle()
        checks.equal(world.everOpened, opened, "the same set spelled differently made a new connection")
        checks.equal(world.connections, 1, "not one connection per relay after the same set was adopted")
        await checks.eventually("the computer has the acknowledgement of the relays entry") { (self.world.device?.acknowledged ?? 0) >= 1 }
        try checks.done()
    }

    /// ES14. The link's file cannot be read for several upkeeps: the
    /// comparison (which reads the set the link holds, and runs only while
    /// the host knows its file) keeps the connection and opens no other; once
    /// the file can be read again, still the one connection. (When the host
    /// learns that its file cannot be read, at a save or a read, the first
    /// slice's rule ends the connections, nothing about the pairing being
    /// known; that is not a redial, and ES12c covers dialling after it.)
    func testES14UnreadableFileMakesNoRedial() async throws {
        var checks = Checks()
        try await pair(&checks)
        world.settle()
        let opened = world.everOpened
        phone.disk.setUnreadable(true)
        for _ in 0..<4 { await phone.pass(seconds: 6) }
        world.settle()
        checks.equal(world.everOpened, opened, "a connection was opened while the link's file could not be read")
        checks.equal(world.connections, 1, "the connection was not kept while the link's file could not be read")
        phone.disk.setUnreadable(false)
        for _ in 0..<4 { await phone.pass(seconds: 6) }
        world.settle()
        checks.equal(world.everOpened, opened, "a connection was opened once the file could be read again, the set unchanged")
        checks.equal(world.connections, 1, "not one connection per relay once the file could be read again")
        let reconciled = await phone.snapshot.reconciled
        checks.isTrue(reconciled, "the session did not stay open")
        try checks.done()
    }
}
