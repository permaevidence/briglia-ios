import BrigliaLink
import XCTest

/// Slice 5, Codex round 3: the checks of
/// R3-1 (DELETE spacing after the 72-hour sweep and when the retry record is
/// not saved). R3-1a and R3-1b were first run on the earlier revision,
/// where they failed (the reproductions, 6 extra DELETEs in 6 ticks with no
/// time passing: the original test log).
/// The old-code run compiles this file with `-D OLDCODE_S5R3`, which waits
/// with fixed sleeps instead of this round's `uploadsDeleting` and leaves
/// out its other seams. Every host is a fake one on 127.0.0.1; the guard is on.
final class SliceFiveRoundThreeTests: XCTestCase {
    private var world: TestWorld!
    private var host: FakeBlobHost!
    private var guardBefore = 0

    override func setUp() async throws {
        BlobHTTP.networkGuard = true
        guardBefore = BlobHTTP.guardRefusals
        world = TestWorld(clock: ManualClock())
        host = try FakeBlobHost()
    }

    override func tearDown() async throws {
        let refusals = BlobHTTP.guardRefusals
        world = nil
        host = nil
        if refusals != guardBefore { throw Checks.Failed(failures: ["the network guard refused a request"]) }
    }

    /// A ledger whose updates can be made to fail (reads, adds and removals work).
    final class UpdateFails: UploadLedger, @unchecked Sendable {
        let inner = MemoryUploadLedger()
        private let lock = NSLock()
        private var failing = false
        func failUpdates(_ value: Bool) { lock.withLock { failing = value } }
        func records() throws -> [UploadRecord] { try inner.records() }
        func add(_ record: UploadRecord) throws { try inner.add(record) }
        func markAccepted(sha256: String, host: String) throws { try inner.markAccepted(sha256: sha256, host: host) }
        func remove(sha256: String, host: String) throws { try inner.remove(sha256: sha256, host: host) }
        func update(_ record: UploadRecord) throws {
            if lock.withLock({ failing }) { throw CocoaError(.fileWriteUnknown) }
            try inner.update(record)
        }
        #if !OLDCODE_S5R3
        // (Round 4) the conditional writes the product uses since R4-1.
        func updateIfNewer(_ record: UploadRecord) throws {
            if lock.withLock({ failing }) { throw CocoaError(.fileWriteUnknown) }
            try inner.updateIfNewer(record)
        }
        func removeIfCurrent(_ decidedFrom: UploadRecord) throws { try inner.removeIfCurrent(decidedFrom) }
        #endif
    }

    private func deletes() -> Int { host.requests.filter { $0.hasPrefix("DELETE") }.count }

    private static let hour: Double = 3_600

    /// An upload whose PUT outcome is not known (the client's 1-second
    /// timeout passes while the host holds it), in a chat deleted with the
    /// pairing standing: its record is the cleanup's. No pass has run, so
    /// no DELETE yet.
    private func uncertainUpload(ledger: any UploadLedger, steps: [Int64]) async throws -> TestPhone {
        var files = FileConfiguration(blossom: .loopback, hosts: [host.base], vault: MemoryFileVault(), ledger: ledger)
        files.blossom.timing.uploadSeconds = 1
        files.fetchRetryMilliseconds = [1_000]
        files.deleteRetryMilliseconds = steps
        let phone = TestPhone(world: world, blobs: files)
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        var waited = Checks()
        await waited.eventually("paired") { let s = await phone.snapshot; return s.phase == .paired && s.reconciled }
        host.set([.held])
        try await phone.host.sendFiles([OutgoingFile(bytes: Array("uncertain \(UUID().uuidString)".utf8), name: "p.jpg", mime: "image/jpeg", fileClass: .photo)], caption: nil)
        await waited.eventually("the PUT is held") { self.host.requests.contains { $0.hasPrefix("PUT") } }
        let scope = await phone.snapshot.scope
        try await phone.host.deleteChat(assistant: try XCTUnwrap(scope?.assistant))
        try await Task.sleep(nanoseconds: 2_500_000_000)  // the client's timeout
        try waited.done()
        return phone
    }

    /// Time passes (or not), then every DELETE it started is answered and
    /// its outcome taken in.
    private func step(_ phone: TestPhone, seconds: Double = 0, _ checks: inout Checks) async {
        await phone.pass(seconds: seconds)
        #if OLDCODE_S5R3
        try? await Task.sleep(nanoseconds: 300_000_000)
        #else
        await checks.eventually("the DELETEs are answered") { await phone.snapshot.uploadsDeleting == 0 }
        #endif
    }

    /// R3-1a. The sweep's final DELETE goes exactly once; when it fails, the
    /// next one waits for the backoff like any other retry (no DELETE per
    /// tick), and exactly one comes at the deadline.
    func testR31FailedFinalDeleteIsSpacedLikeAnyRetry() async throws {
        var checks = Checks()
        let ledger = MemoryUploadLedger()
        let phone = try await uncertainUpload(ledger: ledger, steps: [3_600_000])
        checks.equal(deletes(), 0, "a DELETE before any pass")
        host.set([.broken])  // every later request is answered 500; the held PUT stays held
        await step(phone, seconds: 72 * Self.hour + 60, &checks)
        checks.equal(deletes(), 1, "R3-1: the sweep's final DELETE is not sent exactly once")
        checks.equal(try ledger.records().count, 1, "a failed final DELETE dropped the record")
        #if !OLDCODE_S5R3
        checks.isTrue(try ledger.records().first?.finalAttempted == true, "the final DELETE is not recorded as sent")
        #endif
        for _ in 0..<6 { await step(phone, &checks) }
        checks.equal(deletes(), 1, "R3-1: after the sweep, a failed final DELETE is sent again at every tick (\(deletes() - 1) more with no time passing)")
        await step(phone, seconds: Self.hour - 60, &checks)
        checks.equal(deletes(), 1, "R3-1: a DELETE before the backoff's deadline")
        await step(phone, seconds: 61, &checks)
        checks.equal(deletes(), 2, "R3-1: not exactly one DELETE at the backoff's deadline")
        for _ in 0..<4 { await step(phone, &checks) }
        checks.equal(deletes(), 2, "R3-1: the retry after the deadline is not spaced either")
        host.release()
        await phone.host.stop()
        try checks.done()
    }

    /// R3-1b. Saving the retry deadline fails before the sweep: the record and
    /// its key stay, and DELETEs are still spaced (no DELETE per tick).
    func testR31FailedRetryRecordStillSpacesDeletes() async throws {
        var checks = Checks()
        let ledger = UpdateFails()
        let phone = try await uncertainUpload(ledger: ledger, steps: [3_600_000])
        ledger.failUpdates(true)
        host.set([])  // DELETEs are answered "not there"; the held PUT stays held
        await step(phone, &checks)
        checks.equal(deletes(), 1, "the first DELETE did not go")
        checks.equal(try ledger.records().count, 1, "the record and its key are gone")
        #if !OLDCODE_S5R3
        let unsaved = await phone.snapshot.uploadRecordsUnsaved
        checks.equal(unsaved, 1, "the unsaved retry record is not reported")
        #endif
        for _ in 0..<6 { await step(phone, &checks) }
        checks.equal(deletes(), 1, "R3-1: with the retry record not saved, a DELETE is sent at every tick (\(deletes() - 1) more with no time passing)")
        host.release()
        await phone.host.stop()
        try checks.done()
    }

    /// R3-1c (control). A deadline beyond the sweep does not hold back the
    /// sweep's final DELETE; its "not there" then settles the record.
    func testR31SweepSendsItsFinalDeleteDespiteALaterDeadline() async throws {
        var checks = Checks()
        let ledger = MemoryUploadLedger()
        let phone = try await uncertainUpload(ledger: ledger, steps: [100 * 3_600_000])
        host.set([])  // "not there"
        await step(phone, &checks)
        checks.equal(deletes(), 1, "the first DELETE did not go")
        checks.notNil(try ledger.records().first?.nextDeleteAt, "the 100-hour deadline was not stored")
        await step(phone, seconds: 72 * Self.hour + 60, &checks)
        checks.equal(deletes(), 2, "R3-1: the sweep's final DELETE waited for a deadline beyond the sweep")
        checks.isTrue(try ledger.records().isEmpty, "the sweep's \"not there\" did not settle the record")
        host.release()
        await phone.host.stop()
        try checks.done()
    }

    /// R3-1d. The retry record that could not be saved is written once the
    /// ledger takes writes again: bookkeeping only, no extra DELETE.
    func testR31UnsavedRetryRecordIsWrittenLaterWithoutADelete() async throws {
        var checks = Checks()
        let ledger = UpdateFails()
        let phone = try await uncertainUpload(ledger: ledger, steps: [3_600_000])
        ledger.failUpdates(true)
        host.set([])
        await step(phone, &checks)
        checks.equal(deletes(), 1, "the first DELETE did not go")
        checks.isNil(try ledger.records().first?.nextDeleteAt, "the test's failed update was written")
        ledger.failUpdates(false)
        for _ in 0..<3 { await step(phone, &checks) }
        let stored = try ledger.records().first
        checks.equal(stored?.deleteAttempts, 1, "R3-1: the unsaved retry record is not written later")
        checks.notNil(stored?.nextDeleteAt, "R3-1: the unsaved deadline is not written later")
        checks.equal(deletes(), 1, "R3-1: writing the retry record took another DELETE")
        #if !OLDCODE_S5R3
        let unsaved = await phone.snapshot.uploadRecordsUnsaved
        checks.equal(unsaved, 0, "the written record is still reported unsaved")
        #endif
        host.release()
        await phone.host.stop()
        try checks.done()
    }

    /// R3-1e. The deadline kept only in memory does not survive a restart:
    /// with the retry record still unsaved, the restarted phone sends at
    /// most one DELETE, then waits again.
    func testR31AfterARestartAtMostOneDeleteThenItWaits() async throws {
        var checks = Checks()
        let ledger = UpdateFails()
        let phone = try await uncertainUpload(ledger: ledger, steps: [3_600_000])
        ledger.failUpdates(true)
        host.set([])
        await step(phone, &checks)
        checks.equal(deletes(), 1, "the first DELETE did not go")
        await phone.restart()
        await checks.eventually("paired again after the restart") {
            let snapshot = await phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        for _ in 0..<6 { await step(phone, &checks) }
        checks.lessThan(deletes() - 1, 2, "R3-1: after a restart, \(deletes() - 1) DELETEs with no time passing (at most one)")
        checks.equal(try ledger.records().count, 1, "the record and its key are gone")
        host.release()
        await phone.host.stop()
        try checks.done()
    }

    /// R3-1f. A failed final DELETE whose record was saved, then a restart:
    /// the restarted phone does not send the final DELETE again; its next
    /// DELETE waits for the stored deadline (exactly once, across runs too).
    func testR31FailedFinalDeleteIsNotResentAfterARestart() async throws {
        var checks = Checks()
        let ledger = MemoryUploadLedger()
        let phone = try await uncertainUpload(ledger: ledger, steps: [3_600_000])
        host.set([.broken])
        await step(phone, seconds: 72 * Self.hour + 60, &checks)
        checks.equal(deletes(), 1, "the sweep's final DELETE did not go")
        await phone.restart()
        await checks.eventually("paired again after the restart") {
            let snapshot = await phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        for _ in 0..<6 { await step(phone, &checks) }
        checks.equal(deletes(), 1, "R3-1: after a restart, the failed final DELETE is sent again before its deadline (\(deletes() - 1) more)")
        await step(phone, seconds: Self.hour, &checks)
        checks.equal(deletes(), 2, "R3-1: not exactly one DELETE at the stored deadline after a restart")
        checks.equal(try ledger.records().count, 1, "a failed DELETE dropped the record")
        host.release()
        await phone.host.stop()
        try checks.done()
    }

    /// R3-1g. Before the sweep: a failed DELETE whose deadline was saved, then
    /// a restart: the restarted phone waits for the stored deadline.
    func testR31SavedDeadlineHoldsAcrossARestart() async throws {
        var checks = Checks()
        let ledger = MemoryUploadLedger()
        let phone = try await uncertainUpload(ledger: ledger, steps: [3_600_000])
        host.set([])  // "not there"
        await step(phone, &checks)
        checks.equal(deletes(), 1, "the first DELETE did not go")
        checks.notNil(try ledger.records().first?.nextDeleteAt, "the deadline was not stored")
        await phone.restart()
        await checks.eventually("paired again after the restart") {
            let snapshot = await phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        for _ in 0..<6 { await step(phone, &checks) }
        checks.equal(deletes(), 1, "R3-1: after a restart, a DELETE before the stored deadline")
        await step(phone, seconds: Self.hour, &checks)
        checks.equal(deletes(), 2, "the DELETE at the stored deadline did not go")
        host.release()
        await phone.host.stop()
        try checks.done()
    }
}
