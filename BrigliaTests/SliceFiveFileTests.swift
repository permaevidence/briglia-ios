import BrigliaLink
import XCTest

/// The app's fifth slice (the CLI's stage S10, the phone's side): files the
/// computer sends are fetched, checked, decrypted and kept before they are
/// acknowledged; files the user sends are sealed, uploaded (or put in the
/// relays' fallback) and named by their caption. Every host here is a fake
/// one on 127.0.0.1, and the network guard is on.
final class SliceFiveFileTests: XCTestCase {
    private var world: TestWorld!
    private var phone: TestPhone!
    private var host: FakeBlobHost!
    private var vault: MemoryFileVault!
    private var ledger: MemoryUploadLedger!
    private var guardBefore = 0

    override func setUp() async throws {
        BlobHTTP.networkGuard = true
        guardBefore = BlobHTTP.guardRefusals
        world = TestWorld(clock: ManualClock())
        host = try FakeBlobHost()
        // (Round 1's R1 oddity: thrown, not only recorded.)
        guard host.port != 0 else { throw Checks.Failed(failures: ["the fake file host did not start"]) }
        vault = MemoryFileVault()
        ledger = MemoryUploadLedger()
        phone = TestPhone(world: world, realFiles: true, blobs: configuration(hosts: [host.base]))
    }

    override func tearDown() async throws {
        await phone?.host.stop()
        let refusals = BlobHTTP.guardRefusals
        XCTAssertEqual(refusals, guardBefore, "the network guard refused a request: something tried to leave loopback")
        // (Round 3, Codex's note) released before anything is thrown.
        phone = nil
        world = nil
        host = nil
        // (Round 1's R1 oddity: thrown too, so it cannot be lost.)
        if refusals != guardBefore { throw Checks.Failed(failures: ["the network guard refused a request: something tried to leave loopback"]) }
    }

    private func configuration(hosts: [String]) -> FileConfiguration {
        var files = FileConfiguration(blossom: .loopback, hosts: hosts, vault: vault, ledger: ledger)
        files.fetchRetryMilliseconds = [1_000, 2_000]
        return files
    }

    private func paired() async throws {
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        var checks = Checks()
        await checks.eventually("paired and reconciled") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        try checks.done()
    }

    /// The computer uploads a file to `to` and sends it (as S10's
    /// `PhoneLinkService.sendFile` does), and its plain bytes.
    @discardableResult
    private func computerSends(
        _ plain: [UInt8] = Array("the computer's file \(UUID().uuidString)".utf8), to hosts: [FakeBlobHost]? = nil,
        name: String = "notes.txt", mime: String = "text/plain", fileClass: LinkEnvelope.FileClass = .file, size: Int64? = nil
    ) throws -> [UInt8] {
        var entropy = SystemEntropy()
        let sealed = try BlobCipher.seal(plain, entropy: &entropy)
        let urls = (hosts ?? [host]).map { $0.put(sealed.stored) }
        var description = BlobCipher.description(of: sealed, url: urls[0], fallbackURLs: Array(urls.dropFirst()), mimeType: mime)
        if let size {
            description = DirectMessage.FileDescription(
                url: description.url, mimeType: description.mimeType, keyHex: description.keyHex, nonceHex: description.nonceHex,
                encryptedSHA256: description.encryptedSHA256, originalSHA256: description.originalSHA256, encryptedSize: size,
                dimensions: nil, fallbackURLs: [])
        }
        try world.act { _, assistant, now in try assistant.postFile(description, name: name, fileClass: fileClass, now: now) }
        return plain
    }

    private var fileRow: ChatRow? { get async { await phone.rows.first { $0.kind == .file && $0.direction == .incoming } } }
    private var acknowledged: Int64 { world.device?.acknowledged ?? 0 }

    // MARK: Received

    /// F1. A file is acknowledged only once it is kept: while its host does
    /// not answer, the computer's position stays below it (and below a text
    /// that came after it); once the host answers, the plain bytes are in
    /// the vault and everything is acknowledged.
    func testFileIsAcknowledgedOnlyOnceKept() async throws {
        var checks = Checks()
        try await paired()
        host.set([.held])
        let plain = try computerSends()
        try world.act { _, assistant, now in try assistant.post("after the file", now: now) }
        await checks.eventually("both rows are stored") {
            await self.phone.pass(seconds: 1)
            return await self.phone.rows.filter { $0.direction == .incoming }.count >= 2
        }
        let row = await fileRow
        let file = try XCTUnwrap(row?.number)
        for _ in 0..<5 { await phone.pass(seconds: 1) }
        checks.lessThan(acknowledged, file, "the file was acknowledged before it was kept")
        let receiving = await phone.snapshot.filesReceiving
        checks.equal(receiving, [row!.localID])
        checks.isFalse(vault.has(scope: row!.scope, id: row!.localID))
        host.release()
        await checks.eventually("kept and acknowledged") {
            await self.phone.pass(seconds: 1)
            return self.vault.has(scope: row!.scope, id: row!.localID) && self.acknowledged >= file + 1
        }
        checks.equal(vault.bytes(scope: row!.scope, id: row!.localID), plain)
        checks.equal(FileInfo.decoded(row!.text)?.name, "notes.txt")
        try checks.done()
    }

    /// F2. A file whose host says "not there" is not acknowledged: the
    /// computer may upload it again (S10 §5, step 5). It is said never to
    /// have come, and acknowledged, only once the computer's 72 hours (and
    /// an hour more) are over.
    func testGoneFileWaitsThenExpires() async throws {
        var checks = Checks()
        try await paired()
        host.set([.gone])
        try computerSends()
        await checks.eventually("stored") {
            await self.phone.pass(seconds: 1)
            return await self.fileRow != nil
        }
        let stored = await fileRow
        let file = try XCTUnwrap(stored?.number)
        for _ in 0..<10 { await phone.pass(seconds: 3) }
        checks.lessThan(acknowledged, file, "a file that was not there was acknowledged")
        let waiting = await fileRow
        checks.isNil(waiting?.code)
        await phone.pass(seconds: 74 * 3_600)
        await checks.eventually("said never to have come, and acknowledged") {
            await self.phone.pass(seconds: 3)
            return await self.fileRow?.code == "unreceived-expired" && self.acknowledged >= file
        }
        try checks.done()
    }

    /// F3. The first URL serves bytes that do not decrypt: the fallback's
    /// are kept. Nothing that does not decrypt is ever kept.
    func testCorruptFirstHostFallsBackToTheNext() async throws {
        var checks = Checks()
        try await paired()
        let second = try FakeBlobHost()
        host.set([.corrupt])
        let plain = try computerSends(to: [host, second])
        await checks.eventually("kept from the second host") {
            await self.phone.pass(seconds: 1)
            guard let row = await self.fileRow else { return false }
            return self.vault.has(scope: row.scope, id: row.localID)
        }
        let found = await fileRow
        let row = try XCTUnwrap(found)
        checks.equal(vault.bytes(scope: row.scope, id: row.localID), plain)
        checks.equal(second.requests.filter { $0.hasPrefix("GET") }.count, 1)
        try checks.done()
    }

    /// F4. Every URL serves bytes that do not decrypt: nothing is kept, the
    /// row says the file never came, and it is acknowledged (it never will).
    func testCorruptEverywhereGivesUp() async throws {
        var checks = Checks()
        try await paired()
        host.set([.corrupt])
        try computerSends()
        await checks.eventually("given up and acknowledged") {
            await self.phone.pass(seconds: 1)
            guard let row = await self.fileRow, let number = row.number else { return false }
            return row.code == "unreceived-corrupt" && self.acknowledged >= number
        }
        checks.equal(vault.count, 0, "bytes that do not decrypt were kept")
        try checks.done()
    }

    /// F5. A redirect is not followed: one request, to the file's own URL.
    func testRedirectIsNotFollowed() async throws {
        var checks = Checks()
        try await paired()
        host.set([.redirect])
        try computerSends()
        await checks.eventually("stored") {
            await self.phone.pass(seconds: 1)
            return await self.fileRow != nil
        }
        for _ in 0..<4 { await phone.pass(seconds: 3) }
        let found = await fileRow
        let row = try XCTUnwrap(found)
        checks.isFalse(vault.has(scope: row.scope, id: row.localID))
        checks.lessThan(acknowledged, row.number ?? 0, "a redirected file was acknowledged")
        checks.isTrue(host.requests.allSatisfy { $0.hasPrefix("GET /") && !$0.contains("elsewhere") })
        try checks.done()
    }

    /// F6. A body sent chunked is read whole.
    func testChunkedBodyIsKept() async throws {
        var checks = Checks()
        try await paired()
        host.set([.chunked])
        let plain = try computerSends(Array(repeating: 0x41, count: 5_000))
        await checks.eventually("kept") {
            await self.phone.pass(seconds: 1)
            guard let row = await self.fileRow else { return false }
            return self.vault.bytes(scope: row.scope, id: row.localID) == plain
        }
        try checks.done()
    }

    /// F7. A file larger than the cap by its description is not fetched:
    /// it is said, and acknowledged.
    func testTooLargeIsNotFetched() async throws {
        var checks = Checks()
        try await paired()
        try computerSends(size: Int64(BlossomClient.maximumStoredBytes) + 1)
        await checks.eventually("refused as too large and acknowledged") {
            await self.phone.pass(seconds: 1)
            guard let row = await self.fileRow, let number = row.number else { return false }
            return row.code == "unreceived-too_large" && self.acknowledged >= number
        }
        checks.isFalse(host.requests.contains { $0.hasPrefix("GET") }, "a file over the cap was fetched")
        try checks.done()
    }

    /// F8. A file sent through the relays (S10's fallback) is checked and
    /// kept the same way.
    func testInlineFileIsKept() async throws {
        var checks = Checks()
        try await paired()
        let plain = Array("small and inline".utf8)
        var entropy = SystemEntropy()
        let sealed = try BlobCipher.seal(plain, entropy: &entropy)
        let description = BlobCipher.description(of: sealed, url: DirectMessage.inlineURL, mimeType: "text/plain")
        try world.act { _, assistant, now in
            try assistant.postFile(description, inline: BlobCipher.base64(sealed.stored), name: "small.txt", fileClass: .file, now: now)
        }
        await checks.eventually("kept and acknowledged") {
            await self.phone.pass(seconds: 1)
            guard let row = await self.fileRow, let number = row.number else { return false }
            return self.vault.bytes(scope: row.scope, id: row.localID) == plain && self.acknowledged >= number
        }
        checks.isTrue(host.requests.isEmpty)
        try checks.done()
    }

    /// F9. The app ends while a file is being fetched: after the restart
    /// the file is fetched again, kept, and only then acknowledged.
    func testRestartWhileFetching() async throws {
        var checks = Checks()
        try await paired()
        host.set([.held])
        let plain = try computerSends()
        await checks.eventually("stored") {
            await self.phone.pass(seconds: 1)
            return await self.fileRow != nil
        }
        let found = await fileRow
        let row = try XCTUnwrap(found)
        await phone.restart()
        host.release()
        await checks.eventually("kept after the restart, then acknowledged") {
            await self.phone.pass(seconds: 1)
            return self.vault.bytes(scope: row.scope, id: row.localID) == plain && self.acknowledged >= (row.number ?? .max)
        }
        try checks.done()
    }

    /// F19. A file that was fetched and checked but could not be kept (the
    /// vault's write failed) is not acknowledged; it is fetched again and
    /// acknowledged once kept.
    func testFileThatCouldNotBeKeptIsNotAcknowledged() async throws {
        var checks = Checks()
        try await paired()
        vault.failNextKeeps(1)
        let plain = try computerSends()
        // No time passes on the clock: the one try cannot be followed by a
        // second (the next is a second away).
        await checks.eventually("tried once") {
            await self.phone.pass(seconds: 0)
            return self.host.requests.filter { $0.hasPrefix("GET") }.count >= 1
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        for _ in 0..<3 { await phone.pass(seconds: 0) }
        let found = await fileRow
        let row = try XCTUnwrap(found)
        checks.equal(host.requests.filter { $0.hasPrefix("GET") }.count, 1)
        checks.isFalse(vault.has(scope: row.scope, id: row.localID), "the vault's failure was not one")
        checks.lessThan(acknowledged, row.number ?? 0, "a file that was not kept was acknowledged")
        await checks.eventually("kept on a later try, then acknowledged") {
            await self.phone.pass(seconds: 1)
            return self.vault.bytes(scope: row.scope, id: row.localID) == plain && self.acknowledged >= (row.number ?? .max)
        }
        checks.greaterOrEqual(host.requests.filter { $0.hasPrefix("GET") }.count, 2)
        try checks.done()
    }

    // MARK: Sent

    private func sample(_ name: String = "photo.jpg", bytes: [UInt8]? = nil, fileClass: LinkEnvelope.FileClass = .photo) -> OutgoingFile {
        OutgoingFile(bytes: bytes ?? Array("a photo, really \(UUID().uuidString)".utf8), name: name, mime: "image/jpeg", fileClass: fileClass)
    }

    /// F10. A file and its caption: the file is uploaded (with its own
    /// key's authorization), named by the caption in `of`, and the caption
    /// follows it under that id. What the host holds decrypts to the file.
    func testFileWithCaptionIsUploadedAndNamed() async throws {
        var checks = Checks()
        try await paired()
        let file = sample()
        try await phone.host.sendFiles([file], caption: "look at this")
        await checks.eventually("the computer has the file and the caption") {
            await self.phone.pass(seconds: 1)
            return self.world.act { _, assistant, _ in assistant.files.count == 1 && assistant.texts.contains("look at this") }
        }
        let received = try XCTUnwrap(world.act { _, assistant, _ in assistant.files.first })
        let captionID = world.act { _, assistant, _ in assistant.textIDs.last }
        checks.equal(received.attachedTo, captionID, "the file does not name its caption")
        checks.equal(received.name, "photo.jpg")
        checks.equal(received.fileClass, .photo)
        checks.isNil(received.inline)
        // (What was uploaded: it may already be deleted, the computer having
        // answered.)
        let stored = try XCTUnwrap(host.uploaded(received.description.encryptedSHA256))
        checks.equal(try BlobCipher.decrypt(stored, description: received.description), file.bytes)
        checks.isTrue(host.everyWriteCarriedANostrHeader)
        let rows = await phone.rows.filter { $0.direction == .outgoing }
        checks.equal(rows.map(\.kind), [.file, .text], "the caption is not after its file")
        try checks.done()
    }

    /// F11. Once the computer answered for a file, its uploads are deleted
    /// (and their records go).
    func testUploadIsDeletedAfterTheAnswer() async throws {
        var checks = Checks()
        try await paired()
        try await phone.host.sendFiles([sample()], caption: nil)
        await checks.eventually("uploaded, answered, then deleted") {
            await self.phone.pass(seconds: 1)
            let answered = self.world.act { _, assistant, _ in assistant.files.count == 1 }
            return answered && self.host.count == 0 && ((try? self.ledger.records()) ?? []).isEmpty
        }
        checks.isTrue(host.requests.contains { $0.hasPrefix("DELETE /") })
        try checks.done()
    }

    /// F12. No host takes it and it is small: it goes through the relays.
    func testNoHostSmallFileGoesInline() async throws {
        var checks = Checks()
        phone = TestPhone(world: world, realFiles: true, blobs: configuration(hosts: []))
        try await paired()
        let file = sample(bytes: Array(repeating: 7, count: 10_000))
        try await phone.host.sendFiles([file], caption: nil)
        await checks.eventually("the computer has it inline") {
            await self.phone.pass(seconds: 1)
            return self.world.act { _, assistant, _ in assistant.files.first?.inline != nil }
        }
        let received = try XCTUnwrap(world.act { _, assistant, _ in assistant.files.first })
        let stored = try XCTUnwrap(BlobCipher.fromBase64(received.inline ?? ""))
        checks.equal(try BlobCipher.decrypt(stored, description: received.description), file.bytes)
        try checks.done()
    }

    /// F13. No host takes it and it is over 256 KB: not sent, and said.
    func testNoHostLargeFileIsRefused() async throws {
        var checks = Checks()
        host.set([.refuseUploads])
        try await paired()
        try await phone.host.sendFiles([sample(bytes: Array(repeating: 9, count: 300_000))], caption: nil)
        await checks.eventually("refused with its reason") {
            await self.phone.pass(seconds: 1)
            return await self.phone.rows.contains { $0.kind == .file && $0.state == .refused && $0.code == "too_large_for_relays" }
        }
        checks.isTrue(world.act { _, assistant, _ in assistant.files.isEmpty })
        try checks.done()
    }

    /// F14. A file over 50 MB is not taken at all.
    func testOverFiftyMegabytesIsRefused() async throws {
        var checks = Checks()
        try await paired()
        do {
            try await phone.host.sendFiles([sample(bytes: Array(repeating: 1, count: BlossomClient.maximumFileBytes + 1))], caption: nil)
            checks.require(false, "a file over 50 MB was taken")
        } catch PhoneHost.Refusal.tooLarge {
        }
        let outgoing = await phone.rows.filter { $0.direction == .outgoing }
        checks.isTrue(outgoing.isEmpty)
        try checks.done()
    }

    /// F15. A voice note is a file of class `voice` (the computer
    /// transcribes it), with no caption.
    func testVoiceNoteIsAVoiceFile() async throws {
        var checks = Checks()
        try await paired()
        try await phone.host.sendFiles([sample("voice.m4a", fileClass: .voice)], caption: nil)
        await checks.eventually("the computer has the voice note") {
            await self.phone.pass(seconds: 1)
            return self.world.act { _, assistant, _ in assistant.files.first?.fileClass == .voice }
        }
        checks.isNil(world.act { _, assistant, _ in assistant.files.first?.attachedTo })
        try checks.done()
    }

    // MARK: Rules

    /// F16. The default configuration reaches no file host (the CLI's
    /// lesson of 2026-11-23): no endpoint at all, no host to upload to.
    func testDefaultConfigurationReachesNoHost() throws {
        var checks = Checks()
        let files = PhoneHost.Configuration().files
        checks.isTrue(files.hosts.isEmpty)
        for url in BlossomClient.defaultHosts + ["http://127.0.0.1:1/x"] {
            checks.isNil(files.blossom.endpoint(url), "the default configuration would reach \(url)")
        }
        try checks.done()
    }

    /// F17. Production rules: https only, no private or local address, no
    /// credentials, no redirect target taken.
    func testProductionAddressRules() throws {
        var checks = Checks()
        let production = BlossomClient.production
        checks.notNil(production.endpoint("https://nostr.download/abc"))
        for refused in [
            "http://nostr.download/abc", "https://127.0.0.1/x", "https://10.1.2.3/x", "https://192.168.1.1/x", "https://172.16.0.1/x",
            "https://169.254.1.1/x", "https://[::1]/x", "https://[fd00::1]/x", "https://user:pw@nostr.download/x", "ftp://nostr.download/x",
            "https://0.0.0.0/x", "https://100.64.0.1/x",
        ] {
            checks.isNil(production.endpoint(refused), "production would fetch \(refused)")
        }
        try checks.done()
    }

    /// F18. The guard: a name is refused before it is looked up, any other
    /// address before it is dialled (nothing reaches the network).
    func testNetworkGuardRefusesBeforeAnyLookupOrDial() async throws {
        var checks = Checks()
        let before = BlobHTTP.guardRefusals
        let byName = await BlossomClient.production.download("https://nostr.download/abc", maximumBytes: 10)
        checks.equal(byName, .unavailable)
        let byAddress = await BlossomClient.production.download("https://93.184.216.34/abc", maximumBytes: 10)
        checks.equal(byAddress, .unavailable)
        checks.equal(BlobHTTP.guardRefusals, before + 2)
        guardBefore = BlobHTTP.guardRefusals
        try checks.done()
    }
}
