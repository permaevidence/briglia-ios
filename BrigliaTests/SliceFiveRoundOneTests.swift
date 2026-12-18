import BrigliaLink
import Network
import XCTest

/// Slice 5, Codex round 1: the checks of
/// R1 to R8 (the screens' R10 is in BrigliaModelTests, R9 is
/// `tools/check-live-launches.py`). Every test here failed on the product
/// at `d8dab2e` (the old-code run compiles this file with `-D OLDCODE_S5R1`; the
/// tests that need this round's seams are left out there and named in the
/// request). Every host is a fake one on 127.0.0.1; the network guard is on.
final class SliceFiveRoundOneTests: XCTestCase {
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
        BlobHTTP.resolverForTesting = nil
        world = nil
        host = nil
        // (Round 2, note) cleaned up first, then thrown (as every check here).
        XCTAssertEqual(refusals, guardBefore, "the network guard refused a request")
        if refusals != guardBefore { throw Checks.Failed(failures: ["the network guard refused a request"]) }
    }

    private func files(vault: any FileVault, ledger: any UploadLedger = MemoryUploadLedger(), hosts: [String]? = nil) -> FileConfiguration {
        var files = FileConfiguration(blossom: .loopback, hosts: hosts ?? [host.base], vault: vault, ledger: ledger)
        files.fetchRetryMilliseconds = [1_000, 2_000]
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

    private func sendFromComputer(_ plain: [UInt8], inline: Bool = false, name: String = "notes.txt") throws {
        var entropy = SystemEntropy()
        let sealed = try BlobCipher.seal(plain, entropy: &entropy)
        if inline {
            let description = BlobCipher.description(of: sealed, url: DirectMessage.inlineURL, mimeType: "application/octet-stream")
            try world.act { _, assistant, now in
                try assistant.postFile(description, inline: BlobCipher.base64(sealed.stored), name: name, fileClass: .file, now: now)
            }
        } else {
            let description = BlobCipher.description(of: sealed, url: host.put(sealed.stored), mimeType: "text/plain")
            try world.act { _, assistant, now in try assistant.postFile(description, name: name, fileClass: .file, now: now) }
        }
    }

    private func fileRow(_ phone: TestPhone) async -> ChatRow? {
        await phone.rows.first { $0.kind == .file && $0.direction == .incoming }
    }

    private func chatErased(_ phone: TestPhone, _ assistant: String) -> Bool {
        if case .value(let rows) = phone.chat.inner.rows(of: assistant) { return rows.isEmpty }
        return false
    }

    // MARK: R1

    /// R1. A file sent in several parts, whose first keep fails: the
    /// acknowledgement never stops inside its parts (it is held below the
    /// whole entry); after a restart the link brings the whole file again
    /// and it is kept; it is never acknowledged before it is kept.
    func testR1MultipartFileIsNotSplitByTheHeldAcknowledgement() async throws {
        var checks = Checks()
        let vault = MemoryFileVault()
        let phone = TestPhone(world: world, blobs: files(vault: vault))
        try await paired(phone)
        try world.act { _, assistant, now in try assistant.post("before the file", now: now) }
        await checks.eventually("the text is stored") {
            await phone.pass(seconds: 0)
            return await phone.rows.contains { $0.text == "before the file" }
        }
        let textRows = await phone.rows
        let before = try XCTUnwrap(textRows.first { $0.text == "before the file" }?.number)
        vault.failNextKeeps(1)
        var entropy = SystemEntropy()
        let plain = entropy.nextBytes(150_000)  // ~200 KB of base64: several relay parts
        try sendFromComputer(plain, inline: true, name: "big.bin")
        await checks.eventually("the file's row is stored") {
            await phone.pass(seconds: 0)
            return await self.fileRow(phone) != nil
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let stored = await fileRow(phone)
        let row = try XCTUnwrap(stored)
        let last = try XCTUnwrap(row.number)
        checks.require(last - before > 1, "the test's file did not take several parts")
        checks.require(!vault.has(scope: row.scope, id: row.localID), "the test's failed keep did not fail")
        let early = acknowledged
        checks.require(early <= before, "R1: acknowledged \(early), inside the file's parts \(before + 1)...\(last)")
        await phone.restart()
        // (Round 3) waits in real time, with a deadline, for the relay to
        // bring every part again and the file to be kept (before: ten clock
        // passes and no real wait, which a busy Mac could outrun). One clock
        // second per look, every quarter of a real second.
        var kept = false
        var ackBeyondUnkept = false
        let keepBy = Date().addingTimeInterval(30)
        while Date() < keepBy {
            await phone.pass(seconds: 1)
            if vault.has(scope: row.scope, id: row.localID) {
                kept = true
                break
            }
            if acknowledged >= last { ackBeyondUnkept = true }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        checks.require(kept, "R1: after the restart the multipart file is not kept within 30 s")
        checks.require(!ackBeyondUnkept, "R1: the file was acknowledged before it was kept")
        try world.act { _, assistant, now in try assistant.post("after the file", now: now) }
        let textBy = Date().addingTimeInterval(30)
        var textStored = false
        while Date() < textBy {
            await phone.pass(seconds: 1)
            if await phone.rows.contains(where: { $0.text == "after the file" }) {
                textStored = true
                break
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        checks.require(textStored, "the later text was not stored within 30 s")
        for _ in 0..<3 { await phone.pass(seconds: 2) }
        kept = vault.has(scope: row.scope, id: row.localID)
        checks.require(kept || acknowledged < last, "R1: a later text carried the acknowledgement past a file that was never kept")
        checks.require(!kept || vault.bytes(scope: row.scope, id: row.localID) == plain, "R1: the kept bytes are not the file")
        await phone.host.stop()
        try checks.done()
    }

    // MARK: R2

    /// R2. The save that writes a kept file's acknowledgement fails (before
    /// writing): the acknowledgement is still written later, with no new
    /// entry from the computer.
    func testR2FailedAcknowledgementWriteIsRetried() async throws {
        var checks = Checks()
        let vault = MemoryFileVault()
        let phone = TestPhone(world: world, blobs: files(vault: vault))
        try await paired(phone)
        host.set([.held])
        try sendFromComputer(Array("held file \(UUID().uuidString)".utf8))
        await checks.eventually("the fetch is in flight") {
            await phone.pass(seconds: 0)
            return self.host.requests.contains { $0.hasPrefix("GET") }
        }
        let stored = await fileRow(phone)
        let row = try XCTUnwrap(stored)
        let number = try XCTUnwrap(row.number)
        checks.require(acknowledged < number, "the test's file was acknowledged before it was kept")
        phone.disk.failNextSaves(1)
        host.release()
        await checks.eventually("kept") { vault.has(scope: row.scope, id: row.localID) }
        try await Task.sleep(nanoseconds: 300_000_000)
        for _ in 0..<10 { await phone.pass(seconds: 2) }
        checks.require(acknowledged >= number, "R2: a kept file's acknowledgement that failed to save is never written again (\(acknowledged) < \(number))")
        await phone.host.stop()
        try checks.done()
    }

    // MARK: R3

    /// R3a. "Remove and erase" while a file is being fetched: the fetch
    /// that completes afterwards does not put the erased chat's file back.
    func testR3FetchCompletingAfterEraseDoesNotRefillTheVault() async throws {
        var checks = Checks()
        let vault = MemoryFileVault()
        let phone = TestPhone(world: world, blobs: files(vault: vault))
        try await paired(phone)
        host.set([.held])
        try sendFromComputer(Array("held file \(UUID().uuidString)".utf8))
        await checks.eventually("the fetch is in flight") {
            await phone.pass(seconds: 0)
            return self.host.requests.contains { $0.hasPrefix("GET") }
        }
        let stored = await fileRow(phone)
        let row = try XCTUnwrap(stored)
        let device = try XCTUnwrap(phone.keys.current?.publicKey)
        try world.act { _, assistant, now in try assistant.unpair(device, erase: true, now: now) }
        await checks.eventually("removed and its chat erased") {
            await phone.snapshot.phase == .unpaired && self.chatErased(phone, row.scope.assistant)
        }
        // No tick in between (a tick's `serviceFiles` dropped the record
        // before this round, and hid the defect).
        host.release()
        try await Task.sleep(nanoseconds: 800_000_000)
        checks.require(!vault.has(scope: row.scope, id: row.localID), "R3: the erased chat's file was written into the vault after the erase")
        await phone.host.stop()
        try checks.done()
    }

    /// R3b. A plain removal and a new pairing while the old pairing's file
    /// is still being fetched: the new pairing's file has the same stream
    /// number. It is still received, and not acknowledged before it is kept.
    func testR3NewPairingFileWithTheSameNumberIsReceived() async throws {
        var checks = Checks()
        let vault = MemoryFileVault()
        let phone = TestPhone(world: world, blobs: files(vault: vault))
        try await paired(phone)
        host.set([.held])
        try sendFromComputer(Array("old pairing's file \(UUID().uuidString)".utf8), name: "old.txt")
        await checks.eventually("the old fetch is in flight") {
            await phone.pass(seconds: 0)
            return self.host.requests.contains { $0.hasPrefix("GET") }
        }
        let oldStored = await fileRow(phone)
        let oldRow = try XCTUnwrap(oldStored)
        let device = try XCTUnwrap(phone.keys.current?.publicKey)
        try world.act { _, assistant, now in try assistant.unpair(device, now: now) }
        await checks.eventually("removed") { await phone.snapshot.phase == .unpaired }
        // Paired again, with no tick of the phone (none would have dropped the
        // old record before this round either: see the R3a note).
        try await phone.host.pair(payload: try world.offer())
        await checks.eventually("paired again") {
            let snapshot = await phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        let plain = Array("new pairing's file \(UUID().uuidString)".utf8)
        try sendFromComputer(plain, name: "new.txt")
        await checks.eventually("the new file's row is stored") {
            await phone.rows.contains { $0.kind == .file && $0.direction == .incoming && $0.scope != oldRow.scope }
        }
        let newStored = await phone.rows.first { $0.kind == .file && $0.direction == .incoming && $0.scope != oldRow.scope }
        let newRow = try XCTUnwrap(newStored)
        checks.require(newRow.number == oldRow.number, "the test's two files do not share a stream number (\(String(describing: oldRow.number)), \(String(describing: newRow.number)))")
        for _ in 0..<4 {
            world.tickAssistants()
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let early = acknowledged
        checks.require(early < (newRow.number ?? 0), "R3: the new pairing's file was acknowledged (\(early)) before it was kept")
        host.release()
        await checks.eventually("the new file is kept") {
            await phone.pass(seconds: 1)
            return vault.has(scope: newRow.scope, id: newRow.localID)
        }
        checks.require(vault.bytes(scope: newRow.scope, id: newRow.localID) == plain, "R3: the new pairing's file was not received")
        checks.require(!vault.has(scope: oldRow.scope, id: oldRow.localID), "R3: the ended pairing's late fetch was kept")
        await phone.host.stop()
        try checks.done()
    }

    // MARK: R4

    /// A vault whose erases can be made to fail.
    final class FlakyVault: FileVault, @unchecked Sendable {
        let inner = MemoryFileVault()
        private let lock = NSLock()
        private var failErases = 0
        func failNextErases(_ count: Int) { lock.withLock { failErases = count } }
        func keep(_ bytes: [UInt8], scope: ChatScope, id: String) throws { try inner.keep(bytes, scope: scope, id: id) }
        func url(scope: ChatScope, id: String) -> URL? { inner.url(scope: scope, id: id) }
        func has(scope: ChatScope, id: String) -> Bool { inner.has(scope: scope, id: id) }
        func settle(scope: ChatScope, id: String) throws { guard inner.has(scope: scope, id: id) else { throw CocoaError(.fileNoSuchFile) } }
        func erase(assistant: String, before: Int64?) throws {
            let fail = lock.withLock { () -> Bool in
                guard failErases > 0 else { return false }
                failErases -= 1
                return true
            }
            if fail { throw CocoaError(.fileWriteUnknown) }
            try inner.erase(assistant: assistant, before: before)
        }
    }

    private func keptFile(_ phone: TestPhone, _ vault: FlakyVault) async throws -> ChatRow {
        try sendFromComputer(Array("kept file \(UUID().uuidString)".utf8))
        var waited = Checks()
        await waited.eventually("kept") {
            await phone.pass(seconds: 1)
            guard let row = await self.fileRow(phone) else { return false }
            return vault.has(scope: row.scope, id: row.localID)
        }
        try waited.done()
        let stored = await fileRow(phone)
        return try XCTUnwrap(stored)
    }

    /// R4a. "Remove and erase" whose vault erase fails once, then the app
    /// ends: after the restart the kept file is still erased.
    func testR4FailedVaultEraseSurvivesARestart() async throws {
        var checks = Checks()
        let vault = FlakyVault()
        let phone = TestPhone(world: world, blobs: files(vault: vault))
        try await paired(phone)
        let row = try await keptFile(phone, vault)
        vault.failNextErases(1)
        let device = try XCTUnwrap(phone.keys.current?.publicKey)
        try world.act { _, assistant, now in try assistant.unpair(device, erase: true, now: now) }
        await checks.eventually("removed") { await phone.snapshot.phase == .unpaired }
        try await Task.sleep(nanoseconds: 300_000_000)
        checks.require(vault.has(scope: row.scope, id: row.localID), "the test's failed vault erase did not fail")
        await phone.restart()
        for _ in 0..<6 { await phone.pass(seconds: 3) }
        checks.require(!vault.has(scope: row.scope, id: row.localID), "R4: after a restart the erased chat's file stays in the vault for ever")
        await phone.host.stop()
        try checks.done()
    }

    /// R4b. "Delete this chat" whose vault erase fails once, then the app
    /// ends: after the restart the kept file is still erased.
    func testR4DeleteThisChatSurvivesAFailedVaultErase() async throws {
        var checks = Checks()
        let vault = FlakyVault()
        let phone = TestPhone(world: world, blobs: files(vault: vault))
        try await paired(phone)
        let row = try await keptFile(phone, vault)
        vault.failNextErases(1)
        try await phone.host.deleteChat(assistant: row.scope.assistant)
        checks.require(vault.has(scope: row.scope, id: row.localID), "the test's failed vault erase did not fail")
        await phone.restart()
        for _ in 0..<6 { await phone.pass(seconds: 3) }
        checks.require(!vault.has(scope: row.scope, id: row.localID), "R4: after a restart the deleted chat's file stays in the vault for ever")
        await phone.host.stop()
        try checks.done()
    }

    // MARK: R5

    /// R5a. The upload ledger (each upload's private deletion key) is kept
    /// out of backups.
    func testR5UploadLedgerIsExcludedFromBackup() throws {
        var checks = Checks()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("r5-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = DiskUploadLedger(url: directory.appendingPathComponent("files/uploads.json"))
        try ledger.add(UploadRecord(itemID: "a", sha256: String(repeating: "0", count: 64), host: "http://127.0.0.1:1", keyHex: String(repeating: "1", count: 64), at: 0))
        let file = try ledger.url.resourceValues(forKeys: [.isExcludedFromBackupKey])
        let folder = try ledger.url.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey])
        checks.require(file.isExcludedFromBackup == true, "R5: uploads.json (per-upload private keys) would be backed up")
        checks.require(folder.isExcludedFromBackup == true, "R5: the ledger's folder would be backed up")
        checks.require(try ledger.records().count == 1, "the ledger did not keep its record")
        try checks.done()
    }

    #if !OLDCODE_S5R1
    private struct FlushRefused: Error {}

    /// R5b. A keep whose folder flush fails throws (the file is not
    /// acknowledged); the next keep of the same file returns only once the
    /// flush succeeds. An erase whose flush fails throws.
    func testR5VaultFlushFailuresAreReported() throws {
        var checks = Checks()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("r5b-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = DiskFileVault(directory: directory)
        let scope = ChatScope(assistant: String(repeating: "a", count: 64), device: String(repeating: "b", count: 64), wipe: 0)
        // Fails the flush of a folder that holds a kept file (the flush after
        // a keep's rename), or any flush (`all`).
        var failing = true
        var all = false
        vault.flush = { url in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            if failing, all || names.contains(where: { !$0.hasPrefix(".") }) { throw FlushRefused() }
            try DurableFile.flushDirectory(url)
        }
        checks.require((try? vault.keep([1, 2, 3], scope: scope, id: "f1")) == nil, "R5: a keep whose folder flush failed returned success")
        checks.require((try? vault.keep([1, 2, 3], scope: scope, id: "f1")) == nil, "R5: a file left by a failed flush was returned as kept")
        failing = false
        checks.require((try? vault.keep([1, 2, 3], scope: scope, id: "f1")) != nil, "R5: the keep after the flush recovered failed")
        let folder = try XCTUnwrap(vault.url(scope: scope, id: "f1")).deletingLastPathComponent()
        let values = try folder.resourceValues(forKeys: [.isExcludedFromBackupKey])
        checks.require(values.isExcludedFromBackup == true, "the vault's folder would be backed up")
        failing = true
        all = true
        checks.require((try? vault.erase(assistant: scope.assistant, before: nil)) == nil, "R5: an erase whose flush failed returned success")
        failing = false
        checks.require((try? vault.erase(assistant: scope.assistant, before: nil)) != nil, "R5: the erase after the flush recovered failed")
        checks.require(!vault.has(scope: scope, id: "f1"), "R5: the erased file is still there")
        try checks.done()
    }

    /// R5d (found by this round's laboratory run: "Delete this chat" on a
    /// phone that never kept a file stayed owed for ever, and the next
    /// pairing with that assistant never came): erasing from a vault whose
    /// folder was never created succeeds, at once and on the host.
    func testR5EraseOfAVaultNeverWrittenSucceeds() async throws {
        var checks = Checks()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("r5d-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = DiskFileVault(directory: directory)
        checks.require((try? vault.erase(assistant: String(repeating: "c", count: 64), before: nil)) != nil, "R5: erasing from a vault never written failed")
        checks.require((try? vault.erase(assistant: String(repeating: "c", count: 64), before: 3)) != nil, "R5: erasing a generation from a vault never written failed")
        let phone = TestPhone(world: world, blobs: files(vault: vault))
        try await paired(phone)
        let scope = await phone.snapshot.scope
        let assistant = try XCTUnwrap(scope?.assistant)
        try await phone.host.deleteChat(assistant: assistant)
        for _ in 0..<3 { await phone.pass(seconds: 2) }
        var owed: [String] = ["unreadable"]
        if case .value(let list) = phone.chat.inner.owed() { owed = list }
        if case .absent = phone.chat.inner.owed() { owed = [] }
        checks.require(owed.isEmpty, "R5: \"Delete this chat\" with a vault never written stays owed: \(owed)")
        await phone.host.stop()
        try checks.done()
    }

    /// R5c. An add to the ledger whose flush fails throws, and the upload
    /// it was for is not tried (durable before the PUT).
    func testR5UploadIsNotTriedWhenItsRecordIsNotDurable() async throws {
        var checks = Checks()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("r5c-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = DiskUploadLedger(url: directory.appendingPathComponent("files/uploads.json"))
        ledger.flush = { _ in throw FlushRefused() }
        var entropy = SystemEntropy()
        let sealed = try BlobCipher.seal(Array("not durable".utf8), entropy: &entropy)
        let way = await FileUpload.upload(sealed, itemID: "i", hosts: [host.base], blossom: .loopback, ledger: ledger, now: { 0 })
        checks.require(!host.requests.contains { $0.hasPrefix("PUT") }, "R5: the upload was tried though its record was not durable")
        checks.require(way == .inline, "R5: \(way)")
        try checks.done()
    }
    #endif

    // MARK: R6

    /// R6. A PUT still on its way when its chat is erased and a new pairing
    /// begins: the cleanup does not drop the upload's record (and key)
    /// while that PUT can still commit; once it has, the upload is deleted.
    func testR6CleanupDoesNotForgetAnUploadStillOnItsWay() async throws {
        var checks = Checks()
        let ledger = MemoryUploadLedger()
        let phone = TestPhone(world: world, blobs: files(vault: MemoryFileVault(), ledger: ledger))
        try await paired(phone)
        host.set([.held])
        try await phone.host.sendFiles([OutgoingFile(bytes: Array("a photo \(UUID().uuidString)".utf8), name: "p.jpg", mime: "image/jpeg", fileClass: .photo)], caption: nil)
        await checks.eventually("the PUT is held") { self.host.requests.contains { $0.hasPrefix("PUT") } }
        checks.require(try ledger.records().count == 1, "the upload was not recorded before its PUT")
        let device = try XCTUnwrap(phone.keys.current?.publicKey)
        try world.act { _, assistant, now in try assistant.unpair(device, erase: true, now: now) }
        await checks.eventually("removed") { await phone.snapshot.phase == .unpaired }
        try await phone.host.pair(payload: try world.offer())
        await checks.eventually("paired again") {
            let snapshot = await phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        // New requests are answered; the first PUT stays held.
        host.set([])
        for _ in 0..<4 { await phone.pass(seconds: 1) }
        try await Task.sleep(nanoseconds: 300_000_000)
        // (Round 3) no DELETE while the PUT is on its way: since round 2 a
        // "not there" for an upload whose outcome is not known keeps the
        // record anyway (RR3), so the record alone no longer shows the guard.
        checks.equal(host.requests.filter { $0.hasPrefix("DELETE") }.count, 0, "R6: a DELETE was sent while its PUT was still on its way")
        host.release()
        try await Task.sleep(nanoseconds: 500_000_000)
        for _ in 0..<4 { await phone.pass(seconds: 2) }
        let records = try ledger.records()
        checks.require(!(host.count > 0 && records.isEmpty), "R6: the host holds the upload and the phone has no record or key to delete it")
        await checks.eventually("the upload is deleted once its PUT is over") {
            await phone.pass(seconds: 1)
            return self.host.count == 0 && ((try? ledger.records())?.isEmpty ?? false)
        }
        checks.require(host.count == 0, "R6: the orphaned upload was never deleted")
        await phone.host.stop()
        try checks.done()
    }

    // MARK: R7

    /// A chat store whose N-th add fails (before writing).
    final class NthAddFails: ChatStore {
        let inner: SQLiteChatStore
        var failAddNumber: Int?
        private(set) var adds = 0
        init(url: URL) { inner = SQLiteChatStore(url: url) }
        func rows(of assistant: String) -> Stored<[ChatRow]> { inner.rows(of: assistant) }
        var updateRequests: any UpdateRequestStore { inner.updateRequests }
        func add(_ row: ChatRow) throws {
            adds += 1
            if let failAddNumber, adds == failAddNumber { throw CocoaError(.fileWriteUnknown) }
            try inner.add(row)
        }
        func setState(_ state: ChatRow.State, code: String?, itemID: String, scope: ChatScope) throws {
            try inner.setState(state, code: code, itemID: itemID, scope: scope)
        }
        func resubmit(localID: String, itemID: String, scope: ChatScope) throws { try inner.resubmit(localID: localID, itemID: itemID, scope: scope) }
        func setIncomingCode(_ code: String?, localID: String, scope: ChatScope) throws {
            try inner.setIncomingCode(code, localID: localID, scope: scope)
        }
        func erase(assistant: String) throws { try inner.erase(assistant: assistant) }
        func eraseChat(continuing scope: ChatScope, file: LinkFileProbe.Contents) throws {
            try inner.eraseChat(continuing: scope, file: file)
        }
        func erase(assistant: String, before wipe: Int64) throws { try inner.erase(assistant: assistant, before: wipe) }
        func owePurge(assistant: String, before wipe: Int64) throws { try inner.owePurge(assistant: assistant, before: wipe) }
        func purges() -> Stored<[Purge]> { inner.purges() }
        func releasePurge(assistant: String, before wipe: Int64) throws { try inner.releasePurge(assistant: assistant, before: wipe) }
        func known() -> Stored<[KnownChat]> { inner.known() }
        func endPairing(_ scope: ChatScope, name: String, held: Set<String>, at: Int64) throws {
            try inner.endPairing(scope, name: name, held: held, at: at)
        }
        func carry(localID: String, as row: ChatRow) throws { try inner.carry(localID: localID, as: row) }
        func owe(assistant: String) throws { try inner.owe(assistant: assistant) }
        func owed() -> Stored<[String]> { inner.owed() }
        func release(assistant: String) throws { try inner.release(assistant: assistant) }
    }

    private func customPhone(_ store: NthAddFails) -> PhoneHost {
        var configuration = PhoneHost.Configuration()
        configuration.files = files(vault: MemoryFileVault())
        configuration.deviceName = "Test iPhone"
        configuration.runsTicker = false
        return PhoneHost(
            keys: MemoryKeyStore(), storage: MemoryLinkStorage(disk: MemoryDisk()), chat: store, factory: world.factory, clock: world.clock,
            configuration: configuration) { _ in }
    }

    private func pairCustom(_ phone: PhoneHost) async throws {
        await phone.start()
        try await phone.pair(payload: try world.offer())
        var waited = Checks()
        await waited.eventually("paired and reconciled") {
            let snapshot = await phone.snapshot()
            return snapshot.phase == .paired && snapshot.reconciled
        }
        try waited.done()
    }

    private func passCustom(_ phone: PhoneHost, seconds: Double) async {
        world.clock.advance(seconds: seconds)
        await phone.tick()
        world.tickAssistants()
        await phone.tick()
    }

    private func store(_ name: String) -> (NthAddFails, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try? DurableFile.prepareDirectory(directory)
        return (NthAddFails(url: directory.appendingPathComponent("chat.sqlite")), directory)
    }

    /// R7a. The caption's row cannot be stored: nothing of the batch reaches
    /// the computer, and the file's row says "not sent".
    func testR7CaptionWithoutItsRowIsNotSent() async throws {
        var checks = Checks()
        let (store, directory) = store("r7a")
        defer { try? FileManager.default.removeItem(at: directory) }
        let phone = customPhone(store)
        try await pairCustom(phone)
        store.failAddNumber = store.adds + 2  // the file's row is stored, the caption's is not
        let threw = (try? await phone.sendFiles([OutgoingFile(bytes: Array("photo".utf8), name: "p.jpg", mime: "image/jpeg", fileClass: .photo)], caption: "secret caption")) == nil
        for _ in 0..<5 { await passCustom(phone, seconds: 1) }
        let rows = await phone.currentRows()
        let texts = world.texts
        let files = world.act { _, assistant, _ in assistant.files.count }
        checks.require(!rows.contains { $0.text == "secret caption" }, "the test's failed caption row was stored")
        checks.require(!texts.contains("secret caption"), "R7a: the caption reached the computer though the phone has no row for it")
        checks.require(files == 0, "R7a: the file left without its caption")
        checks.require(threw, "R7a: the interface was not told the files did not leave")
        let file = rows.first { $0.direction == .outgoing && $0.kind == .file }
        checks.require(file?.state == .refused && file?.code == ChatRow.unsent, "R7a: the file's row says \(String(describing: file?.state)), not 'not sent'")
        await phone.stop()
        try checks.done()
    }

    /// R7b. Two files, the second row cannot be stored: the first row does
    /// not stay "Sending…" with nothing sending it.
    func testR7PartialBatchLeavesNoRowSending() async throws {
        var checks = Checks()
        let (store, directory) = store("r7b")
        defer { try? FileManager.default.removeItem(at: directory) }
        let phone = customPhone(store)
        try await pairCustom(phone)
        store.failAddNumber = store.adds + 2
        let threw = (try? await phone.sendFiles([
            OutgoingFile(bytes: Array("one".utf8), name: "1.jpg", mime: "image/jpeg", fileClass: .photo),
            OutgoingFile(bytes: Array("two".utf8), name: "2.jpg", mime: "image/jpeg", fileClass: .photo),
        ], caption: nil)) == nil
        checks.require(threw, "the test's failed second row did not fail")
        for _ in 0..<5 { await passCustom(phone, seconds: 1) }
        let rows = await phone.currentRows().filter { $0.direction == .outgoing && $0.kind == .file }
        checks.require(rows.count == 1, "\(rows.count) file rows")
        checks.require(!rows.contains { $0.state == .draft || $0.state == .queued }, "R7b: \(rows.map(\.state)): a row stays 'Sending…' with nothing sending it")
        checks.require(world.act { _, assistant, _ in assistant.files.isEmpty }, "R7b: part of a failed batch reached the computer")
        await phone.stop()
        try checks.done()
    }

    // MARK: R8 (the hostile answers that do not trap on the old code; the
    // one that does is in SliceFiveRoundOneTrapTests, run alone)

    /// R8. Hostile chunked framing from a loopback host: refused, never a
    /// body, never a trap.
    func testR8HostileChunkFramingIsRefused() async throws {
        var checks = Checks()
        let answers: [(String, [UInt8])] = [
            ("an endless size line", Array("HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\n\r\n".utf8) + Array(repeating: 0x31, count: 4_000)),
            ("an endless extension", Array("HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\n\r\n1;".utf8) + Array(repeating: 0x61, count: 4_000) + Array("\r\nA\r\n0\r\n\r\n".utf8)),
            ("no CRLF after a chunk", Array("HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nAXY0\r\n\r\n".utf8)),
            ("a size with a sign", Array("HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\n\r\n+1\r\nA\r\n0\r\n\r\n".utf8)),
            ("a negative size", Array("HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\n\r\n-1\r\nA\r\n0\r\n\r\n".utf8)),
            ("a chunk larger than the cap", Array("HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\n\r\nfffff\r\nA\r\n0\r\n\r\n".utf8)),
        ]
        for (what, answer) in answers {
            let raw = try RawHost(answer: answer)
            let result = await BlossomClient.loopback.download("http://127.0.0.1:\(raw.port)/" + String(repeating: "a", count: 64), maximumBytes: 1_000)
            if case .bytes = result { checks.require(false, "R8: \(what) was taken as a body") }
        }
        try checks.done()
    }

    // MARK: Notes (the resolver seam)

    /// Codex's note on F17/M20: a NAME that resolves to a private address
    /// (or to a public and a private one) is refused before any dial; a
    /// name that resolves only to public addresses is not (nothing is
    /// dialled here: only the addresses are asked for).
    func testNameResolvingToAPrivateAddressIsRefused() async throws {
        var checks = Checks()
        let endpoint = try BlobEndpoint(url: "https://files.example.org/abc")
        BlobHTTP.resolverForTesting = { _ in [BlobAddress(literal: "10.0.0.7")!] }
        do {
            _ = try await BlobHTTP.addresses(for: endpoint)
            checks.require(false, "a name resolving to 10.0.0.7 was accepted")
        } catch BlobHTTP.Failure.forbiddenResolution {
        }
        BlobHTTP.resolverForTesting = { _ in [BlobAddress(literal: "93.184.216.34")!, BlobAddress(literal: "::1")!] }
        do {
            _ = try await BlobHTTP.addresses(for: endpoint)
            checks.require(false, "a name resolving to a public and a loopback address was accepted")
        } catch BlobHTTP.Failure.forbiddenResolution {
        }
        BlobHTTP.resolverForTesting = { _ in [BlobAddress(literal: "93.184.216.34")!] }
        let found = try await BlobHTTP.addresses(for: endpoint)
        checks.require(found == [BlobAddress(literal: "93.184.216.34")!], "a public resolution was refused")
        BlobHTTP.resolverForTesting = nil
        try checks.done()
    }
}

/// A raw HTTP answer on 127.0.0.1 (sent once the request arrived).
final class RawHost: @unchecked Sendable {
    let listener: NWListener
    let port: UInt16
    init(answer: [UInt8]) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in if case .ready = state { ready.signal() } }
        listener.newConnectionHandler = { connection in
            connection.start(queue: DispatchQueue(label: "raw"))
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                connection.send(content: Data(answer), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: DispatchQueue(label: "raw-listener"))
        _ = ready.wait(timeout: .now() + 5)
        port = listener.port?.rawValue ?? 0
    }
    deinit { listener.cancel() }
}

/// R8's trap: on `d8dab2e` this test ends the test process ("Swift runtime
/// failure: arithmetic overflow" in `BlobHTTP.Exchange.dechunk`), so it is
/// in a class of its own and run alone there.
final class SliceFiveRoundOneTrapTests: XCTestCase {
    func testR8ChunkSizeOverflowIsRefusedWithoutATrap() async throws {
        BlobHTTP.networkGuard = true
        var checks = Checks()
        let raw = try RawHost(answer: Array("HTTP/1.1 200 X\r\nTransfer-Encoding: chunked\r\n\r\n1\r\nA\r\n7fffffffffffffff\r\n".utf8))
        let result = await BlossomClient.loopback.download("http://127.0.0.1:\(raw.port)/" + String(repeating: "a", count: 64), maximumBytes: 1_000)
        if case .bytes = result { checks.require(false, "R8: a hostile chunked answer was taken as a body") }
        try checks.done()
    }
}
