import BrigliaLink
import XCTest

/// (Media slice, Codex round 1) the link layer's corrections: R1, the
/// composer's 50 MB is the transport's (an original over it keeps the draft
/// and offers the compressed copy); R2, a local deletion changes the
/// composer's place; R3, no named copy can be made between an erase's sweep
/// and the removal of its source.
final class MediaRoundOneLinkTests: XCTestCase {
    private var world: TestWorld!
    private var phone: TestPhone!
    private var guardBefore = 0
    private var root: URL!

    override func setUp() async throws {
        BlobHTTP.networkGuard = true
        guardBefore = BlobHTTP.guardRefusals
        NamedCopies.sweep()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("round-one-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        NamedCopies.afterSweepForTesting = nil
        NamedCopies.sweep()
        try? FileManager.default.removeItem(at: root)
        world?.clock.release()
        await phone?.host.stop()
        let refusals = BlobHTTP.guardRefusals
        phone = nil
        world = nil
        if refusals != guardBefore { throw Checks.Failed(failures: ["the network guard refused a request: something tried to leave loopback"]) }
    }

    private func pairedFront() async throws -> (ChatFront, ManualHop) {
        world = TestWorld(clock: ManualClock())
        phone = TestPhone(world: world, realFiles: true, blobs: FileConfiguration(blossom: .loopback, hosts: [], vault: MemoryFileVault(),
                                                                                 ledger: MemoryUploadLedger()))
        let hop = ManualHop()
        let front = phone.front(hop)
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        var checks = Checks()
        await checks.eventually("paired and reconciled") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        try checks.done()
        hop.run()
        return (front, hop)
    }

    private func done(_ front: ChatFront) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            front.onHost { _ in continuation.resume() }
        }
    }

    private func photo(originalBytes: Int) -> OutgoingFile {
        var file = OutgoingFile(bytes: Array(repeating: 1, count: 2_000), name: "IMG_0001.jpg", mime: "image/jpeg", fileClass: .photo,
                                dimensions: "1200x1600")
        file.original = .copy(bytes: Array(repeating: 2, count: originalBytes), name: "IMG_0001.heic", mime: "image/heic",
                              dimensions: "3024x4032")
        return file
    }

    /// RL1. One limit: the transport's (`BlossomClient.maximumFileBytes`,
    /// 50,000,000 bytes), which the composer's is held to (R1a). At
    /// full quality an original of exactly that goes; one byte more is "too
    /// large" (the compressed copy only when asked for).
    func testTheLimitIsTheTransports() {
        // The composer's own limit (`PickedFile.maximumBytes`, the model's)
        // is held to the same 50,000,000 by the model test R1a.
        XCTAssertEqual(BlossomClient.maximumFileBytes, 50_000_000)
        let fits = photo(originalBytes: 50_000_000)
        XCTAssertEqual(fits.resolved(fullQuality: true)?.bytes.count, 50_000_000)
        let over = photo(originalBytes: 50_000_001)
        XCTAssertNil(over.resolved(fullQuality: true), "an original over the transport's limit was resolved for sending")
        XCTAssertEqual(over.resolved(fullQuality: true, compressTooLarge: true)?.bytes.count, 2_000)
        XCTAssertEqual(over.resolved(fullQuality: false)?.bytes.count, 2_000)
    }

    /// RL2. An original one byte over the limit, at full quality: nothing
    /// is sent, the composer keeps its file and its caption, the chat says
    /// why; "send compressed" then sends the compressed copy.
    func testOverLimitOriginalKeepsTheDraft() async throws {
        var checks = Checks()
        let (front, hop) = try await pairedFront()
        front.attach(photo(originalBytes: 50_000_001))
        front.compose("the caption")
        front.setFullQuality(true)
        checks.isNil(front.sendDraft(), "a draft whose original is over the limit was sent")
        checks.equal(front.draftFiles.count, 1, "the composer lost its file")
        checks.equal(front.draft, "the caption", "the composer lost its caption")
        checks.isTrue(front.extras.contains { $0.kind == .notice }, "the chat did not say why nothing was sent")
        await done(front)
        await phone.pass(seconds: 3)
        checks.isTrue(world.act { _, assistant, _ in assistant.files.isEmpty }, "something was sent")
        front.sendDraft(compressTooLarge: true)
        await done(front)
        hop.run()
        await checks.eventually("the computer has the compressed copy") {
            await self.phone.pass(seconds: 1)
            return self.world.act { _, assistant, _ in assistant.files.count == 1 }
        }
        let files = world.act { _, assistant, _ in assistant.files }
        let sent = try files.map { file in
            try BlobCipher.decrypt(try XCTUnwrap(BlobCipher.fromBase64(file.inline ?? "")), description: file.description)
        }
        checks.equal(sent, [Array(repeating: 1, count: 2_000)], "what was sent is not the compressed copy")
        try checks.done()
    }

    /// RL3. "Delete this chat" changes no pairing and no wipe, so the front
    /// counts its deletions: the composer's place counts them too.
    func testDeletionIsCounted() async throws {
        let (front, _) = try await pairedFront()
        let assistant = try XCTUnwrap(front.place?.assistant)
        let before = front.deletions(of: assistant)
        front.delete(assistant: assistant)
        XCTAssertEqual(front.deletions(of: assistant), before + 1)
        await done(front)
    }

    /// RL4. A named copy asked for between an erase's sweep and the removal
    /// of its source waits for the erase, then fails (its source is gone):
    /// no copy is readable after the erase.
    func testNoCopyBetweenTheSweepAndTheErase() throws {
        let vault = DiskFileVault(directory: root)
        let scope = ChatScope(assistant: "ab12", device: "cd34", wipe: 1)
        try vault.keep(Array("a picture".utf8), scope: scope, id: "row-1")
        let kept = try XCTUnwrap(vault.url(scope: scope, id: "row-1"))
        final class Outcome: @unchecked Sendable { var copy: URL?; var failed = false; var returnedDuringErase = false }
        let outcome = Outcome()
        let finished = DispatchSemaphore(value: 0)
        NamedCopies.afterSweepForTesting = {
            Thread.detachNewThread {
                do { outcome.copy = try NamedCopies.make(from: kept, name: "IMG_0001.jpg", mime: "image/jpeg") } catch { outcome.failed = true }
                finished.signal()
            }
            // The copy is asked for now, between the sweep and the removal:
            // it must wait for the erase.
            outcome.returnedDuringErase = finished.wait(timeout: .now() + 0.5) == .success
            if outcome.returnedDuringErase { finished.signal() }
        }
        try vault.erase(assistant: "ab12", before: nil)
        NamedCopies.afterSweepForTesting = nil
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success, "the copy never finished")
        XCTAssertFalse(outcome.returnedDuringErase, "a named copy was made between the erase's sweep and the removal of its source")
        XCTAssertTrue(outcome.failed, "a named copy was made of an erased file")
        if let copy = outcome.copy { XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "a named copy is readable after the erase") }
        XCTAssertEqual(NamedCopies.count(), 0)
    }
}
