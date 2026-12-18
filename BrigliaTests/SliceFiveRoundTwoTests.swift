import BrigliaLink
import XCTest

/// Slice 5, Codex round 2: the checks of
/// RR1 to RR4 and the parser notes. The RR tests were first run on the
/// earlier revision, where they failed (the reproductions,
/// the original test log); the old-code run
/// compiles this file with `-D OLDCODE_S5R2`, which leaves out what needs
/// this round's seams. Every host is a fake one on 127.0.0.1; the guard is on.
final class SliceFiveRoundTwoTests: XCTestCase {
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

    private func files(
        vault: any FileVault, ledger: any UploadLedger = MemoryUploadLedger(), blossom: BlossomClient = .loopback, deleteSteps: [Int64]? = nil
    ) -> FileConfiguration {
        var files = FileConfiguration(blossom: blossom, hosts: [host.base], vault: vault, ledger: ledger)
        files.fetchRetryMilliseconds = [1_000, 2_000]
        #if !OLDCODE_S5R2
        if let deleteSteps { files.deleteRetryMilliseconds = deleteSteps }
        #endif
        return files
    }

    private func paired(_ phone: TestPhone) async throws {
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        var waited = Checks()
        await waited.eventually("paired and reconciled") {
            let snapshot = await phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        try waited.done()
    }

    private var acknowledged: Int64 { world.device?.acknowledged ?? 0 }

    private func sendFromComputer(_ plain: [UInt8], name: String = "notes.txt") throws {
        var entropy = SystemEntropy()
        let sealed = try BlobCipher.seal(plain, entropy: &entropy)
        let description = BlobCipher.description(of: sealed, url: host.put(sealed.stored), mimeType: "text/plain")
        try world.act { _, assistant, now in try assistant.postFile(description, name: name, fileClass: .file, now: now) }
    }

    private func fileRow(_ phone: TestPhone) async -> ChatRow? {
        await phone.rows.first { $0.kind == .file && $0.direction == .incoming }
    }

    private func gets() -> Int { host.requests.filter { $0.hasPrefix("GET") }.count }
    private func deletes() -> Int { host.requests.filter { $0.hasPrefix("DELETE") }.count }

    private func chatEmpty(_ phone: TestPhone, _ assistant: String) -> Bool {
        if case .value(let rows) = phone.chat.inner.rows(of: assistant) { return rows.isEmpty }
        return false
    }

    // MARK: RR1

    /// RR1a. "Delete this chat" while paired and a file is being fetched:
    /// the fetch that answers afterwards does not put the deleted chat's file
    /// back in the vault.
    func testRR1DeleteWhilePairedDoesNotRefillTheVault() async throws {
        var checks = Checks()
        let vault = MemoryFileVault()
        let phone = TestPhone(world: world, blobs: files(vault: vault))
        try await paired(phone)
        host.set([.held])
        try sendFromComputer(Array("held file \(UUID().uuidString)".utf8))
        await checks.eventually("the fetch is in flight") {
            await phone.pass(seconds: 0)
            return self.gets() >= 1
        }
        let stored = await fileRow(phone)
        let row = try XCTUnwrap(stored)
        try await phone.host.deleteChat(assistant: row.scope.assistant)
        await checks.eventually("the chat is deleted") { self.chatEmpty(phone, row.scope.assistant) }
        let pairedStill = await phone.snapshot.phase == .paired
        checks.isTrue(pairedStill, "the test's deletion ended the pairing")
        host.release()
        try await Task.sleep(nanoseconds: 800_000_000)
        for _ in 0..<3 { await phone.pass(seconds: 1) }
        checks.isFalse(vault.has(scope: row.scope, id: row.localID), "RR1: the deleted chat's file was written into the vault after the deletion")
        let rows = await phone.rows
        checks.isTrue(rows.isEmpty, "RR1: the deleted chat has rows again: \(rows.map(\.kind))")
        await phone.host.stop()
        try checks.done()
    }

    /// RR1b. "Delete this chat" while paired and a file with its caption is
    /// being uploaded: neither reaches the computer without its row; the
    /// upload's record never becomes a row and its blob is deleted.
    func testRR1DeleteWhilePairedHandsNoRowlessUploadOver() async throws {
        var checks = Checks()
        let ledger = MemoryUploadLedger()
        let phone = TestPhone(world: world, blobs: files(vault: MemoryFileVault(), ledger: ledger))
        try await paired(phone)
        let scopeNow = await phone.snapshot.scope
        let assistant = try XCTUnwrap(scopeNow?.assistant)
        host.set([.held])
        try await phone.host.sendFiles(
            [OutgoingFile(bytes: Array("a photo \(UUID().uuidString)".utf8), name: "p.jpg", mime: "image/jpeg", fileClass: .photo)],
            caption: "deleted caption")
        await checks.eventually("the PUT is held") { self.host.requests.contains { $0.hasPrefix("PUT") } }
        try await phone.host.deleteChat(assistant: assistant)
        await checks.eventually("the chat is deleted") { self.chatEmpty(phone, assistant) }
        host.release()
        try await Task.sleep(nanoseconds: 800_000_000)
        for _ in 0..<5 { await phone.pass(seconds: 1) }
        let files = world.act { _, assistant, _ in assistant.files.count }
        checks.equal(files, 0, "RR1: a file of the deleted chat reached the computer without its row")
        checks.isFalse(world.texts.contains("deleted caption"), "RR1: the deleted chat's caption reached the computer without its row")
        let rows = await phone.rows
        checks.isTrue(rows.isEmpty, "RR1: the deleted chat shows rows again: \(rows.map(\.kind))")
        await checks.eventually("the orphaned upload is deleted, its record with it") {
            await phone.pass(seconds: 1)
            return self.host.count == 0 && ((try? ledger.records())?.isEmpty ?? false)
        }
        await phone.host.stop()
        try checks.done()
    }

    /// RR1c. The old work is still held when a new pairing's file takes the
    /// same stream number: the old fetch's answer (corrupt) must not attach
    /// to the new file, which is kept from its own fetch.
    func testRR1OldWorkDoesNotAttachToANewFileWithTheSameNumber() async throws {
        var checks = Checks()
        let vault = MemoryFileVault()
        let phone = TestPhone(world: world, blobs: files(vault: vault))
        try await paired(phone)
        host.set([.held, .corrupt])
        try sendFromComputer(Array("old file \(UUID().uuidString)".utf8), name: "old.txt")
        await checks.eventually("the old fetch is in flight") {
            await phone.pass(seconds: 0)
            return self.gets() >= 1
        }
        let oldStored = await fileRow(phone)
        let oldRow = try XCTUnwrap(oldStored)
        try await phone.host.deleteChat(assistant: oldRow.scope.assistant)
        await checks.eventually("the chat is deleted") { self.chatEmpty(phone, oldRow.scope.assistant) }
        let device = try XCTUnwrap(phone.keys.current?.publicKey)
        try world.act { _, assistant, now in try assistant.unpair(device, now: now) }
        await checks.eventually("removed") { await phone.snapshot.phase == .unpaired }
        try await phone.host.pair(payload: try world.offer())
        await checks.eventually("paired again") {
            let snapshot = await phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        // The new fetch is held too, with good bytes.
        host.set([.held])
        let plain = Array("new file \(UUID().uuidString)".utf8)
        try sendFromComputer(plain, name: "new.txt")
        await checks.eventually("the new row is stored and its fetch in flight") {
            let rows = await phone.rows
            return rows.contains { $0.kind == .file && $0.scope != oldRow.scope } && self.gets() >= 2
        }
        let newStored = await phone.rows.first { $0.kind == .file && $0.scope != oldRow.scope }
        let newRow = try XCTUnwrap(newStored)
        checks.equal(newRow.number, oldRow.number, "the test's files do not share a stream number")
        host.release()
        await checks.eventually("the new file is kept") {
            await phone.pass(seconds: 1)
            return vault.has(scope: newRow.scope, id: newRow.localID)
        }
        let after = await phone.rows.first { $0.localID == newRow.localID }
        checks.isNil(after?.code, "RR1: the old work's answer attached to the new file: \(String(describing: after?.code))")
        checks.equal(vault.bytes(scope: newRow.scope, id: newRow.localID), plain, "RR1: the new file's bytes are not its own")
        checks.isFalse(vault.has(scope: oldRow.scope, id: oldRow.localID), "RR1: the old work was kept")
        await phone.host.stop()
        try checks.done()
    }

    // MARK: RR2

    private struct FlushRefused: Error {}
    private final class Counter: @unchecked Sendable { var value = 0 }

    /// RR2. A keep whose folder flush fails after the rename, then a restart
    /// with the flush still failing: the replayed entry is not acknowledged
    /// on the visible name; the row says "not saved yet"; the settling is
    /// retried on a backoff (no busy loop); once the flush succeeds the file
    /// is acknowledged and no longer shown as unsaved.
    func testRR2ReplayDoesNotTakeAVisibleNameAsDurable() async throws {
        var checks = Checks()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rr2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = DiskFileVault(directory: directory)
        var failing = true
        let attempts = Counter()
        vault.flush = { url in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            if names.contains(where: { !$0.hasPrefix(".") }) {
                attempts.value += 1
                if failing { throw FlushRefused() }
            }
            try DurableFile.flushDirectory(url)
        }
        let phone = TestPhone(world: world, blobs: files(vault: vault))
        try await paired(phone)
        try sendFromComputer(Array("kept, not flushed \(UUID().uuidString)".utf8))
        await checks.eventually("the file was tried") {
            await phone.pass(seconds: 0)
            return self.gets() >= 1
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let stored = await fileRow(phone)
        let row = try XCTUnwrap(stored)
        let number = try XCTUnwrap(row.number)
        checks.isTrue(vault.has(scope: row.scope, id: row.localID), "the test's keep did not reach the rename")
        checks.lessThan(acknowledged, number, "the test's failed flush let the file be acknowledged")
        await phone.restart()
        for _ in 0..<6 { await phone.pass(seconds: 1) }
        checks.lessThan(acknowledged, number, "RR2: after a restart the file was acknowledged on its name, its folder never flushed")
        #if !OLDCODE_S5R2
        let unsaved = await phone.snapshot.filesUnsaved
        checks.equal(unsaved, [row.localID], "RR2: the row does not say the file is not saved yet")
        // No busy loop: with no time passing, nothing is tried again.
        let before = attempts.value
        for _ in 0..<10 { await phone.pass(seconds: 0) }
        checks.equal(attempts.value, before, "RR2: the settling is retried without waiting (a busy loop)")
        #endif
        failing = false
        await checks.eventually("acknowledged once flushed") {
            await phone.pass(seconds: 1)
            return self.acknowledged >= number
        }
        #if !OLDCODE_S5R2
        let unsavedAfter = await phone.snapshot.filesUnsaved
        checks.isTrue(unsavedAfter.isEmpty, "RR2: still shown as not saved after the flush succeeded")
        #endif
        await phone.host.stop()
        try checks.done()
    }

    // MARK: RR3

    /// RR3a. A PUT the client gave up on (its timeout) that the host commits
    /// afterwards: the record and its key survive the DELETE's "not there",
    /// and the backoff's next DELETE removes the late blob long before the
    /// 72-hour sweep.
    func testRR3TimedOutPutKeepsItsRecordAndALateBlobIsDeleted() async throws {
        var checks = Checks()
        let ledger = MemoryUploadLedger()
        var blossom = BlossomClient.loopback
        blossom.timing.uploadSeconds = 1
        let phone = TestPhone(world: world, blobs: files(vault: MemoryFileVault(), ledger: ledger, blossom: blossom, deleteSteps: [5_000, 10_000]))
        try await paired(phone)
        host.set([.held])
        try await phone.host.sendFiles([OutgoingFile(bytes: Array("a photo \(UUID().uuidString)".utf8), name: "p.jpg", mime: "image/jpeg", fileClass: .photo)], caption: nil)
        await checks.eventually("the PUT is held") { self.host.requests.contains { $0.hasPrefix("PUT") } }
        let device = try XCTUnwrap(phone.keys.current?.publicKey)
        try world.act { _, assistant, now in try assistant.unpair(device, erase: true, now: now) }
        await checks.eventually("removed") { await phone.snapshot.phase == .unpaired }
        try await phone.host.pair(payload: try world.offer())
        await checks.eventually("paired again") {
            let snapshot = await phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        host.set([])
        // The client's timeout (1 s) passes; the PUT is still held at the host.
        try await Task.sleep(nanoseconds: 2_500_000_000)
        await checks.eventually("the first DELETE is answered") {
            await phone.pass(seconds: 1)
            return self.deletes() >= 1
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        checks.equal(try ledger.records().count, 1, "RR3: the record was dropped on a \"not there\" while its PUT may still commit")
        host.release()
        try await Task.sleep(nanoseconds: 500_000_000)
        checks.equal(host.count, 1, "the test's late PUT did not commit")
        // The backoff's next DELETE (5 s here; 1 minute in production).
        await checks.eventually("the late blob is deleted on the backoff") {
            await phone.pass(seconds: 2)
            return self.host.count == 0 && ((try? ledger.records())?.isEmpty ?? false)
        }
        await phone.host.stop()
        try checks.done()
    }

    #if !OLDCODE_S5R2
    /// RR3b. An upload whose outcome stays unknown and whose blob has not
    /// arrived: DELETEs on the backoff keep the record; the sweep (72 hours)
    /// makes a final DELETE and only then drops it. (Round 3, Codex's note)
    /// the sweep is best-effort abandonment, not proof that the PUT ended:
    /// the held PUT released after it still lands, with no record left (the
    /// residual orphan, checked at the end as a known limit).
    func testRR3SweepMakesAFinalDeleteBeforeDroppingTheRecord() async throws {
        var checks = Checks()
        let ledger = MemoryUploadLedger()
        var blossom = BlossomClient.loopback
        blossom.timing.uploadSeconds = 1
        let phone = TestPhone(world: world, blobs: files(vault: MemoryFileVault(), ledger: ledger, blossom: blossom, deleteSteps: [5_000]))
        try await paired(phone)
        host.set([.held])
        try await phone.host.sendFiles([OutgoingFile(bytes: Array("never lands \(UUID().uuidString)".utf8), name: "p.jpg", mime: "image/jpeg", fileClass: .photo)], caption: nil)
        await checks.eventually("the PUT is held") { self.host.requests.contains { $0.hasPrefix("PUT") } }
        let scopeNow = await phone.snapshot.scope
        try await phone.host.deleteChat(assistant: try XCTUnwrap(scopeNow?.assistant))
        try await Task.sleep(nanoseconds: 2_500_000_000)  // the PUT times out at the client
        host.set([.gone])  // every later request is answered "not there"; the held PUT stays held
        for _ in 0..<6 {
            await phone.pass(seconds: 3)
            // (Round 3) each DELETE answered and taken in before the next tick.
            await checks.eventually("the DELETEs are answered") { await phone.snapshot.uploadsDeleting == 0 }
        }
        let kept = try ledger.records()
        checks.equal(kept.count, 1, "RR3: a \"not there\" before the sweep dropped the record of an upload whose outcome is not known")
        checks.greaterOrEqual(kept.first?.deleteAttempts ?? 0, 2, "RR3: the DELETE is not retried on the backoff")
        // The backoff spaces them: with no time passing, no DELETE is sent.
        let spaced = deletes()
        for _ in 0..<5 {
            await phone.pass(seconds: 0)
            await checks.eventually("the DELETEs are answered") { await phone.snapshot.uploadsDeleting == 0 }
        }
        checks.equal(deletes(), spaced, "RR3: DELETEs are sent without waiting for the backoff")
        let deletesBefore = deletes()
        await phone.pass(seconds: 72 * 3_600)
        await checks.eventually("the sweep's final DELETE, then the record goes") {
            await phone.pass(seconds: 1)
            return ((try? ledger.records())?.isEmpty ?? false)
        }
        checks.greaterOrEqual(deletes(), deletesBefore + 1, "RR3: the record was dropped at the sweep without a final DELETE")
        host.release()
        // The known limit (round 3): the PUT commits after the final DELETE,
        // and nothing is left to delete it with.
        await checks.eventually("the residual: the late PUT lands with no record") { self.host.count == 1 }
        checks.isTrue(try ledger.records().isEmpty, "a record came back for the late PUT")
        await phone.host.stop()
        try checks.done()
    }
    #endif

    // MARK: RR4

    /// RR4a. A file given up (its code stored), whose acknowledgement could
    /// not be written, then a restart: the replayed entry is settled by the
    /// stored code, not fetched again; the row and the acknowledgement agree.
    func testRR4SettledFileIsNotReopenedByReplay() async throws {
        var checks = Checks()
        let vault = MemoryFileVault()
        let phone = TestPhone(world: world, blobs: files(vault: vault))
        try await paired(phone)
        host.set([.held, .corrupt])
        try sendFromComputer(Array("corrupt everywhere \(UUID().uuidString)".utf8))
        await checks.eventually("the fetch is in flight") {
            await phone.pass(seconds: 0)
            return self.gets() >= 1
        }
        phone.disk.failNextSaves(1)
        host.release()
        await checks.eventually("given up") { await self.fileRow(phone)?.code == "unreceived-corrupt" }
        try await Task.sleep(nanoseconds: 300_000_000)
        let stored = await fileRow(phone)
        let row = try XCTUnwrap(stored)
        let number = try XCTUnwrap(row.number)
        checks.lessThan(acknowledged, number, "the test's failed acknowledgement save did not fail")
        let before = gets()
        host.set([])
        await phone.restart()
        for _ in 0..<6 { await phone.pass(seconds: 1) }
        checks.equal(gets(), before, "RR4: the replayed entry of a file already given up was fetched again")
        let after = await fileRow(phone)
        let kept = vault.has(scope: row.scope, id: row.localID)
        checks.isFalse(kept && after?.code?.hasPrefix("unreceived-") == true, "RR4: the file is kept while its row still says it was not received")
        // The row and the acknowledgement agree: not received, and acknowledged.
        checks.equal(after?.code, "unreceived-corrupt", "RR4: the row lost its settled decision")
        checks.isFalse(kept, "RR4: bytes were kept for a file given up")
        checks.greaterOrEqual(acknowledged, number, "RR4: the settled file is not acknowledged after the restart")
        await phone.host.stop()
        try checks.done()
    }

    /// RR4b. The "not received" code could not be written (so it cannot be
    /// read back): not known. The file is not acknowledged on it, and after a
    /// restart it is fetched again; a good copy is then kept.
    func testRR4UnreadableCodeIsNotKnownAndTheFileIsFetchedAgain() async throws {
        var checks = Checks()
        let vault = MemoryFileVault()
        let phone = TestPhone(world: world, blobs: files(vault: vault))
        try await paired(phone)
        host.set([.held, .corrupt])
        let plain = Array("corrupt first \(UUID().uuidString)".utf8)
        try sendFromComputer(plain)
        await checks.eventually("the fetch is in flight") {
            await phone.pass(seconds: 0)
            return self.gets() >= 1
        }
        phone.chat.failNextIncomingCodes(100)
        host.release()
        try await Task.sleep(nanoseconds: 500_000_000)
        let stored = await fileRow(phone)
        let row = try XCTUnwrap(stored)
        let number = try XCTUnwrap(row.number)
        checks.isNil(row.code, "the test's failed code write was written")
        checks.lessThan(acknowledged, number, "RR4: a file whose decision is not written was acknowledged")
        let before = gets()
        phone.chat.failNextIncomingCodes(0)
        host.set([])
        await phone.restart()
        await checks.eventually("fetched again and kept") {
            await phone.pass(seconds: 1)
            return vault.bytes(scope: row.scope, id: row.localID) == plain && self.acknowledged >= number
        }
        checks.greaterOrEqual(gets(), before + 1, "RR4: not fetched again after an unknown decision")
        let after = await fileRow(phone)
        checks.isNil(after?.code, "RR4: the kept file's row says it was not received")
        await phone.host.stop()
        try checks.done()
    }

    // MARK: Notes: the parser

    /// The last chunk without the trailer section's final CRLF, then the
    /// connection ends: not a body. A head of more than 64 KiB, its end
    /// included: refused.
    func testParserRefusesAMissingFinalCRLFAndAnOversizedHead() async throws {
        var checks = Checks()
        let answers: [(String, [UInt8])] = [
            ("no final CRLF after the last chunk", Array("HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nA\r\n0\r\n".utf8)),
            ("a trailer without its final CRLF", Array("HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nA\r\n0\r\nX-T: 1\r\n".utf8)),
            ("a 70 KiB head", Array(("HTTP/1.1 200 X\r\nX-Pad: " + String(repeating: "a", count: 70_000) + "\r\nContent-Length: 1\r\n\r\nA").utf8)),
        ]
        for (what, answer) in answers {
            let raw = try RawHost(answer: answer)
            let result = await BlossomClient.loopback.download("http://127.0.0.1:\(raw.port)/" + String(repeating: "a", count: 64), maximumBytes: 1_000)
            if case .bytes = result { checks.require(false, "\(what) was taken as a body") }
        }
        // A control: a complete chunked body with a trailer is a body.
        let good = try RawHost(answer: Array("HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nA\r\n0\r\nX-T: 1\r\n\r\n".utf8))
        let result = await BlossomClient.loopback.download("http://127.0.0.1:\(good.port)/" + String(repeating: "a", count: 64), maximumBytes: 1_000)
        checks.equal(result, .bytes(Array("A".utf8)), "a complete chunked body with a trailer was refused")
        try checks.done()
    }
}
