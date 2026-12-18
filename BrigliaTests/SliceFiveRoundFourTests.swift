import BrigliaLink
import XCTest

/// Slice 5, Codex round 4: the checks of
/// R4-1 (an owed write never replaces a newer saved state, in whatever order
/// it arrives) and R4-2 (an owed write ends only when it is applied). R4-1a
/// and R4-2 were first run on the earlier revision, where they failed (the
/// reproductions, the original test log).
/// The old-code run compiles this file with `-D OLDCODE_S5R4`, which leaves
/// out this round's ledger calls and the revision field. Every host is a fake
/// one on 127.0.0.1; the guard is on.
final class SliceFiveRoundFourTests: XCTestCase {
    private var world: TestWorld!
    private var host: FakeBlobHost!
    private var guardBefore = 0
    private var folder: URL?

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
        if let folder { try? FileManager.default.removeItem(at: folder) }
        if refusals != guardBefore { throw Checks.Failed(failures: ["the network guard refused a request"]) }
    }

    /// A memory ledger whose updates fail for records with these attempt
    /// counts, and whose removals can be made to fail.
    final class AttemptFails: UploadLedger, @unchecked Sendable {
        let inner = MemoryUploadLedger()
        private let lock = NSLock()
        private var failing: Set<Int> = []
        private var removesFail = false
        func failAttempts(_ value: Set<Int>) { lock.withLock { failing = value } }
        func failRemoves(_ value: Bool) { lock.withLock { removesFail = value } }
        private func updateFails(_ record: UploadRecord) -> Bool { lock.withLock { failing.contains(record.deleteAttempts ?? 0) } }
        private func removeFails() -> Bool { lock.withLock { removesFail } }
        func records() throws -> [UploadRecord] { try inner.records() }
        func add(_ record: UploadRecord) throws { try inner.add(record) }
        func markAccepted(sha256: String, host: String) throws { try inner.markAccepted(sha256: sha256, host: host) }
        func remove(sha256: String, host: String) throws {
            if removeFails() { throw CocoaError(.fileWriteUnknown) }
            try inner.remove(sha256: sha256, host: host)
        }
        func update(_ record: UploadRecord) throws {
            if updateFails(record) { throw CocoaError(.fileWriteUnknown) }
            try inner.update(record)
        }
        #if !OLDCODE_S5R4
        func updateIfNewer(_ record: UploadRecord) throws {
            if updateFails(record) { throw CocoaError(.fileWriteUnknown) }
            try inner.updateIfNewer(record)
        }
        func removeIfCurrent(_ decidedFrom: UploadRecord) throws {
            if removeFails() { throw CocoaError(.fileWriteUnknown) }
            try inner.removeIfCurrent(decidedFrom)
        }
        #endif
    }

    /// The disk ledger's folder flush, made to fail on demand.
    final class Flushes: @unchecked Sendable {
        enum Mode { case work, firstThenFail, fail }
        private let lock = NSLock()
        private var mode = Mode.work
        private var calls = 0
        private(set) var workedSinceSet = 0
        func set(_ next: Mode) { lock.withLock { mode = next; calls = 0; workedSinceSet = 0 } }
        func flush(_ url: URL) throws {
            let fail: Bool = lock.withLock {
                calls += 1
                switch mode {
                case .work: return false
                case .firstThenFail: return calls > 1
                case .fail: return true
                }
            }
            if fail { throw DurableFile.Failure(step: "flush directory (test)", code: EIO) }
            try DurableFile.flushDirectory(url)
            lock.withLock { workedSinceSet += 1 }
        }
    }

    private static let hour: Int64 = 3_600_000

    private func pairedPhone(ledger: any UploadLedger) async throws -> TestPhone {
        var files = FileConfiguration(blossom: .loopback, hosts: [host.base], vault: MemoryFileVault(), ledger: ledger)
        files.fetchRetryMilliseconds = [1_000]
        files.deleteRetryMilliseconds = [Self.hour]
        let phone = TestPhone(world: world, blobs: files)
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        var waited = Checks()
        await waited.eventually("paired") { let s = await phone.snapshot; return s.phase == .paired && s.reconciled }
        try waited.done()
        return phone
    }

    /// An upload record of no row of this chat (so the cleanup's), with its own key.
    private func record(accepted: Bool = false, nextDeleteAt: Int64? = nil) -> UploadRecord {
        var entropy = SystemEntropy()
        let sha = LinkHex.encode(entropy.nextBytes(32))
        var record = UploadRecord(
            itemID: LinkHex.encode(entropy.nextBytes(8)), sha256: sha, host: host.base,
            keyHex: LinkHex.encode(entropy.nextBytes(32)), at: world.clock.now().milliseconds)
        record.accepted = accepted
        record.nextDeleteAt = nextDeleteAt
        return record
    }

    private func deletes(of record: UploadRecord) -> Int {
        host.requests.filter { $0.hasPrefix("DELETE") && $0.contains(record.sha256) }.count
    }

    private func stored(_ record: UploadRecord, in ledger: any UploadLedger) -> UploadRecord? {
        (try? ledger.records())?.first { $0.sha256 == record.sha256 }
    }

    /// Every DELETE started is answered and taken in.
    private func answered(_ phone: TestPhone, _ checks: inout Checks) async {
        await checks.eventually("the DELETEs are answered") { await phone.snapshot.uploadsDeleting == 0 }
    }

    private func step(_ phone: TestPhone, seconds: Double = 0, _ checks: inout Checks) async {
        await phone.pass(seconds: seconds)
        await answered(phone, &checks)
    }

    /// A newer state of `record` saved by another path (the test writes it
    /// straight into the ledger): a later revision, another deadline.
    private func newerState(of record: UploadRecord, deadline: Int64) -> UploadRecord {
        var newer = record
        newer.deleteAttempts = 7
        newer.nextDeleteAt = deadline
        #if !OLDCODE_S5R4
        newer.revision = (record.revision ?? 0) + 5
        #endif
        return newer
    }

    /// R4-1a. Two uploads A and B whose retry records could not be saved
    /// (owed updates U1). At their deadline both are deleted again in one
    /// batch: A's DELETE is answered and its newer record U2 is saved, B's
    /// is held. A tick meanwhile, with the ledger taking writes again, must
    /// not put A's older U1 back over U2; after B is answered, A's next
    /// DELETE waits for U2's deadline.
    func testR41StaleOwedUpdateDoesNotOverwriteANewerSavedOutcome() async throws {
        var checks = Checks()
        let ledger = AttemptFails()
        let phone = try await pairedPhone(ledger: ledger)
        let a = record(), b = record()
        try ledger.add(a)
        try ledger.add(b)
        ledger.failAttempts([1])
        host.set([])  // "not there"; both outcomes not known: kept
        await step(phone, &checks)
        checks.equal(deletes(of: a), 1, "A's first DELETE did not go")
        checks.equal(deletes(of: b), 1, "B's first DELETE did not go")
        let owed = await phone.snapshot.uploadRecordsUnsaved
        checks.equal(owed, 2, "the two U1 updates are not owed")
        host.set([.heldPath(b.sha256)])
        await phone.pass(seconds: Double(Self.hour) / 1_000 + 1)
        await checks.eventually("A's newer outcome U2 is saved") { self.stored(a, in: ledger)?.deleteAttempts == 2 }
        await checks.eventually("B's second DELETE is held") { self.deletes(of: b) == 2 }
        let newer = stored(a, in: ledger)
        ledger.failAttempts([])
        await phone.pass(seconds: 0)  // B still held
        checks.equal(stored(a, in: ledger)?.deleteAttempts, 2, "R4-1: A's older owed update U1 overwrote its newer saved record U2")
        checks.equal(stored(a, in: ledger)?.nextDeleteAt, newer?.nextDeleteAt, "R4-1: A's newer deadline was replaced by an older one")
        host.release()
        await answered(phone, &checks)
        let before = deletes(of: a)
        for _ in 0..<4 { await step(phone, &checks) }
        checks.equal(deletes(of: a), before, "R4-1: A was deleted again before its newer deadline (\(deletes(of: a) - before) more with no time passing)")
        await phone.host.stop()
        try checks.done()
    }

    /// R4-2. A removal that failed at the folder's flush after its rename (the
    /// record already gone from the visible ledger, another record still
    /// there) stays owed while the flush keeps failing, and is done once it
    /// works: visible absence is not durability.
    func testR42OwedRemovalIsKeptUntilItIsDurable() async throws {
        var checks = Checks()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("s5r4-\(UUID().uuidString)", isDirectory: true)
        folder = dir
        let ledger = DiskUploadLedger(url: dir.appendingPathComponent("uploads.json"))
        let flushes = Flushes()
        ledger.flush = { try flushes.flush($0) }
        let phone = try await pairedPhone(ledger: ledger)
        let a = record(accepted: true)  // a "not there" settles it: removed
        let b = record(nextDeleteAt: world.clock.now().milliseconds + 100 * Self.hour)  // not due
        try ledger.add(a)
        try ledger.add(b)
        host.set([])
        flushes.set(.firstThenFail)  // the removal's first flush works, the one after its rename fails
        // One tick, not a pass (a pass ticks twice: its second tick would
        // already retry the removal, before the state below can be seen).
        await phone.host.tick()
        await answered(phone, &checks)
        checks.equal(deletes(of: a), 1, "A's DELETE did not go")
        checks.equal(try ledger.records().map(\.sha256), [b.sha256], "the test's removal did not reach the rename")
        let owedFirst = await phone.snapshot.uploadRecordsUnsaved
        checks.equal(owedFirst, 1, "the failed removal is not owed")
        flushes.set(.fail)
        await step(phone, &checks)
        let owedStill = await phone.snapshot.uploadRecordsUnsaved
        checks.equal(owedStill, 1, "R4-2: an owed removal whose retry failed again was forgotten because its record is not visible")
        flushes.set(.work)
        await step(phone, &checks)
        checks.greaterOrEqual(flushes.workedSinceSet, 1, "R4-2: once the flush works, the owed removal is not done (no ledger write)")
        let owedAfter = await phone.snapshot.uploadRecordsUnsaved
        checks.equal(owedAfter, 0, "the removal done is still reported owed")
        checks.equal(deletes(of: a), 1, "the owed removal took another DELETE")
        await phone.host.stop()
        try checks.done()
    }

    /// R4-1b. As R4-1a at the sweep: A's newer record U2 is its first failed
    /// final DELETE (`finalAttempted`). The older owed U1, applied while B is
    /// held, must not take that mark back: no second final DELETE goes.
    func testR41StaleOwedUpdateDoesNotUndoTheFinalDeleteMark() async throws {
        var checks = Checks()
        let ledger = AttemptFails()
        let phone = try await pairedPhone(ledger: ledger)
        let a = record(), b = record()
        try ledger.add(a)
        try ledger.add(b)
        ledger.failAttempts([1])
        host.set([])
        await step(phone, &checks)
        checks.equal(deletes(of: a), 1, "A's first DELETE did not go")
        host.set([.broken, .heldPath(b.sha256)])  // A's final DELETE fails (500); B's is held
        await phone.pass(seconds: 72 * 3_600 + 60)
        await checks.eventually("A's failed final DELETE is saved") { self.stored(a, in: ledger)?.deleteAttempts == 2 }
        await checks.eventually("B's final DELETE is held") { self.deletes(of: b) == 2 }
        #if !OLDCODE_S5R4
        checks.isTrue(stored(a, in: ledger)?.finalAttempted == true, "A's failed final DELETE is not marked")
        #endif
        ledger.failAttempts([])
        await phone.pass(seconds: 0)
        #if !OLDCODE_S5R4
        checks.isTrue(stored(a, in: ledger)?.finalAttempted == true, "R4-1: A's older owed update took back the final DELETE's mark")
        #endif
        host.release()
        await answered(phone, &checks)
        let before = deletes(of: a)
        for _ in 0..<4 { await step(phone, &checks) }
        checks.equal(deletes(of: a), before, "R4-1: a second final DELETE of A (\(deletes(of: a) - before) more with no time passing)")
        await phone.host.stop()
        try checks.done()
    }

    /// R4-1c. The older owed write arrives after a newer state saved by
    /// another path (the memory ledger): it does not apply, and the selection
    /// keeps the newer deadline.
    func testR41OlderOwedUpdateAfterANewerStateFromAnotherPathDoesNotApply() async throws {
        var checks = Checks()
        let ledger = AttemptFails()
        let phone = try await pairedPhone(ledger: ledger)
        let a = record()
        try ledger.add(a)
        ledger.failAttempts([1])
        host.set([])
        await step(phone, &checks)
        checks.equal(deletes(of: a), 1, "A's first DELETE did not go")
        let owed = await phone.snapshot.uploadRecordsUnsaved
        checks.equal(owed, 1, "A's U1 is not owed")
        let newer = newerState(of: try XCTUnwrap(stored(a, in: ledger)), deadline: world.clock.now().milliseconds + 100 * Self.hour)
        try ledger.inner.update(newer)  // another path
        ledger.failAttempts([])
        await step(phone, &checks)  // the owed U1 is retried now
        checks.equal(stored(a, in: ledger), newer, "R4-1: an older owed update replaced a newer state saved by another path")
        let left = await phone.snapshot.uploadRecordsUnsaved
        checks.equal(left, 0, "the stale owed update is still owed")
        await step(phone, seconds: Double(Self.hour) / 1_000 + 1, &checks)
        checks.equal(deletes(of: a), 1, "R4-1: A was deleted on the older deadline, not the newer one")
        await phone.host.stop()
        try checks.done()
    }

    /// R4-1d. The same on the disk ledger: the owed write could not be saved
    /// (its folder flush failed before the rename), another path saves a
    /// newer state, the retry does not apply the older one.
    func testR41OlderOwedUpdateDoesNotApplyOnTheDiskLedger() async throws {
        var checks = Checks()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("s5r4-\(UUID().uuidString)", isDirectory: true)
        folder = dir
        let ledger = DiskUploadLedger(url: dir.appendingPathComponent("uploads.json"))
        let flushes = Flushes()
        ledger.flush = { try flushes.flush($0) }
        let phone = try await pairedPhone(ledger: ledger)
        let a = record()
        try ledger.add(a)
        host.set([])
        flushes.set(.fail)
        await phone.host.tick()
        await answered(phone, &checks)
        checks.equal(deletes(of: a), 1, "A's first DELETE did not go")
        checks.isNil(stored(a, in: ledger)?.deleteAttempts, "the test's failed write was saved")
        flushes.set(.work)
        let newer = newerState(of: try XCTUnwrap(stored(a, in: ledger)), deadline: world.clock.now().milliseconds + 100 * Self.hour)
        try ledger.update(newer)  // another path
        await step(phone, &checks)
        checks.equal(stored(a, in: ledger), newer, "R4-1: on the disk ledger an older owed update replaced a newer saved state")
        await phone.host.stop()
        try checks.done()
    }

    /// R4-1e. An owed removal decided from an older state does not remove a
    /// newer state of the record saved by another path.
    func testR41OwedRemovalDoesNotRemoveANewerState() async throws {
        var checks = Checks()
        let ledger = AttemptFails()
        let phone = try await pairedPhone(ledger: ledger)
        let a = record(accepted: true)  // a "not there" settles it: removed
        try ledger.add(a)
        ledger.failRemoves(true)
        host.set([])
        await phone.host.tick()
        await answered(phone, &checks)
        checks.equal(deletes(of: a), 1, "A's DELETE did not go")
        let owed = await phone.snapshot.uploadRecordsUnsaved
        checks.equal(owed, 1, "A's removal is not owed")
        let newer = newerState(of: try XCTUnwrap(stored(a, in: ledger)), deadline: world.clock.now().milliseconds + 100 * Self.hour)
        try ledger.inner.update(newer)  // another path
        ledger.failRemoves(false)
        await step(phone, &checks)
        checks.equal(stored(a, in: ledger), newer, "R4-1: an owed removal decided from an older state removed a newer one")
        await phone.host.stop()
        try checks.done()
    }

    // MARK: Codex slice 5 round 5, the two optional checks (engine-sync slice)

    /// R5-a (Codex's optional check 1). An older owed update keeps failing
    /// while a newer state of the record is stored by another path; the clock
    /// goes past the older (owed) deadline only. The selection reads the owed
    /// state only when it `supersedes` the stored one: here it does not, so
    /// no DELETE goes before the newer deadline, however long the owed write
    /// keeps failing.
    func testR5aOlderOwedUpdateThatKeepsFailingDoesNotSetTheDeadline() async throws {
        var checks = Checks()
        let ledger = AttemptFails()
        let phone = try await pairedPhone(ledger: ledger)
        let a = record()
        try ledger.add(a)
        ledger.failAttempts([1])  // the owed U1 (attempt 1) fails at every retry, for the whole test
        host.set([])
        await step(phone, &checks)
        checks.equal(deletes(of: a), 1, "A's first DELETE did not go")
        let owed = await phone.snapshot.uploadRecordsUnsaved
        checks.equal(owed, 1, "A's U1 is not owed")
        let newer = newerState(of: try XCTUnwrap(stored(a, in: ledger)), deadline: world.clock.now().milliseconds + 100 * Self.hour)
        try ledger.inner.update(newer)  // another path
        // Past U1's deadline (one hour), far before the newer one.
        for _ in 0..<3 { await step(phone, seconds: Double(Self.hour) / 1_000 + 1, &checks) }
        checks.equal(deletes(of: a), 1, "R4-1: the selection took the older owed deadline over a newer stored state (\(deletes(of: a) - 1) more DELETEs)")
        checks.equal(stored(a, in: ledger), newer, "the newer stored state changed")
        await phone.host.stop()
        try checks.done()
    }

    /// R5-b (Codex's optional check 2). An update fails at the folder's flush
    /// after its rename: the visible file already holds it. Its retry is at
    /// an equal revision (nothing newer to write), and the disk ledger still
    /// writes and flushes before the obligation is cleared: while the flush
    /// fails the update stays owed; once it works the owed write ends with a
    /// flush, and no DELETE was added for it.
    func testR5bOwedUpdateAtAnEqualRevisionIsFlushedBeforeItEnds() async throws {
        var checks = Checks()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("s5r5-\(UUID().uuidString)", isDirectory: true)
        folder = dir
        let ledger = DiskUploadLedger(url: dir.appendingPathComponent("uploads.json"))
        let flushes = Flushes()
        ledger.flush = { try flushes.flush($0) }
        let phone = try await pairedPhone(ledger: ledger)
        let a = record()  // not accepted: a "not there" keeps it, with a retry deadline
        try ledger.add(a)
        host.set([])
        flushes.set(.firstThenFail)  // the update's first flush works, the one after its rename fails
        await phone.host.tick()
        await answered(phone, &checks)
        checks.equal(deletes(of: a), 1, "A's DELETE did not go")
        let visible = stored(a, in: ledger)
        checks.equal(visible?.deleteAttempts, 1, "the test's update did not reach the rename (the visible file does not hold it)")
        let owedFirst = await phone.snapshot.uploadRecordsUnsaved
        checks.equal(owedFirst, 1, "the update whose flush failed is not owed")
        flushes.set(.fail)
        await step(phone, &checks)
        let owedStill = await phone.snapshot.uploadRecordsUnsaved
        checks.equal(owedStill, 1, "R4-2: an owed update at an equal revision ended while its flush still fails")
        flushes.set(.work)
        await step(phone, &checks)
        checks.greaterOrEqual(flushes.workedSinceSet, 1, "R4-2: the owed update at an equal revision ended without a flush")
        let owedAfter = await phone.snapshot.uploadRecordsUnsaved
        checks.equal(owedAfter, 0, "the owed update is still reported owed once its flush worked")
        checks.equal(stored(a, in: ledger), visible, "the retry changed the record")
        checks.equal(deletes(of: a), 1, "the owed update took another DELETE")
        await phone.host.stop()
        try checks.done()
    }
}
