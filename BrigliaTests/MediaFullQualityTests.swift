import BrigliaLink
import XCTest

/// The media slice (2026-11-30): the composer's "Full quality" switch, per
/// message, in `ChatFront`. Each file in the composer carries its default
/// copy (compressed) and, when it has one, its original; the message's
/// switch chooses which leaves, and the host only ever sees that one. The
/// computer is the test world's assistant; files go through the relays (no
/// file host), so they are small here. MF2 (OLD) also runs on the product at
/// `5c22847` (with -D OLDCODE_MEDIA: the switch did not exist, the shims at
/// the end make it do nothing) and fails there.
final class MediaFullQualityTests: XCTestCase {
    private var world: TestWorld!
    private var phone: TestPhone!
    private var guardBefore = 0

    override func setUp() async throws {
        BlobHTTP.networkGuard = true
        guardBefore = BlobHTTP.guardRefusals
        world = TestWorld(clock: ManualClock())
        phone = TestPhone(world: world, realFiles: true, blobs: FileConfiguration(blossom: .loopback, hosts: [], vault: MemoryFileVault(),
                                                                                 ledger: MemoryUploadLedger()))
    }

    override func tearDown() async throws {
        world.clock.release()
        await phone?.host.stop()
        let refusals = BlobHTTP.guardRefusals
        phone = nil
        world = nil
        if refusals != guardBefore { throw Checks.Failed(failures: ["the network guard refused a request: something tried to leave loopback"]) }
    }

    private func pairedFront() async throws -> (ChatFront, ManualHop) {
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

    /// A compressed photo and its original (both small enough for the relays).
    private func photo(original: OutgoingFile.Original? = nil) -> OutgoingFile {
        var file = OutgoingFile(bytes: Array(repeating: 1, count: 2_000), name: "IMG_0001.jpg", mime: "image/jpeg", fileClass: .photo,
                                dimensions: "1200x1600")
        file.original = original ?? .copy(bytes: Array(repeating: 2, count: 9_000), name: "IMG_0001.heic", mime: "image/heic",
                                          dimensions: "3024x4032")
        return file
    }

    /// What the computer received: plain bytes, name, type and class of each file.
    private func received(count: Int, _ checks: inout Checks) async throws -> [(bytes: [UInt8], name: String, mime: String, fileClass: LinkEnvelope.FileClass)] {
        await checks.eventually("the computer has \(count) file(s)") {
            await self.phone.pass(seconds: 1)
            return self.world.act { _, assistant, _ in assistant.files.count == count }
        }
        let files = world.act { _, assistant, _ in assistant.files }
        return try files.map { file in
            let stored = try XCTUnwrap(BlobCipher.fromBase64(file.inline ?? ""), "a file did not come through the relays")
            return (try BlobCipher.decrypt(stored, description: file.description), file.name ?? "", file.description.mimeType, file.fileClass ?? .file)
        }
    }

    /// MF1. By default (the switch off) the compressed copy leaves, never
    /// the original.
    func testDefaultSendsTheCompressedCopy() async throws {
        var checks = Checks()
        let (front, hop) = try await pairedFront()
        front.attach(photo())
        checks.isFalse(front.draftFullQuality)
        front.sendDraft()
        await done(front)
        hop.run()
        let got = try await received(count: 1, &checks)
        checks.equal(got.first?.bytes, Array(repeating: 1, count: 2_000), "the default did not send the compressed copy")
        checks.equal(got.first?.name, "IMG_0001.jpg")
        try checks.done()
    }

    /// MF2 (OLD). With "Full quality" on, the original leaves, with its own
    /// name and type; a file with one copy goes as it is.
    func testFullQualitySendsTheOriginal() async throws {
        var checks = Checks()
        let (front, hop) = try await pairedFront()
        front.attach(photo())
        front.attach(OutgoingFile(bytes: Array("a document".utf8), name: "notes.txt", mime: "text/plain", fileClass: .file))
        front.setFullQuality(true)
        checks.isTrue(front.draftFullQuality)
        front.sendDraft()
        await done(front)
        hop.run()
        let got = try await received(count: 2, &checks)
        let photoGot = got.first { $0.fileClass == .photo }
        checks.equal(photoGot?.bytes, Array(repeating: 2, count: 9_000), "\"Full quality\" did not send the original")
        checks.equal(photoGot?.name, "IMG_0001.heic")
        checks.equal(photoGot?.mime, "image/heic")
        checks.equal(got.first { $0.fileClass == .file }?.bytes, Array("a document".utf8))
        try checks.done()
    }

    /// MF3. With "Full quality" on and an original over 50 MB: nothing is
    /// sent (the composer keeps all, the chat says why); with "Send
    /// compressed" that file goes compressed and the others as originals.
    func testOriginalOverTheLimitIsAskedFirst() async throws {
        var checks = Checks()
        let (front, hop) = try await pairedFront()
        var video = OutgoingFile(bytes: Array(repeating: 3, count: 4_000), name: "video.mp4", mime: "video/mp4", fileClass: .file)
        video.original = .tooLarge(80_000_000)
        front.attach(video)
        front.attach(photo())
        front.setFullQuality(true)
        checks.isNil(front.sendDraft())
        checks.equal(front.draftFiles.count, 2, "the composer lost its files")
        checks.isTrue(front.extras.contains { $0.kind == .notice }, "the chat did not say why nothing was sent")
        await done(front)
        await phone.pass(seconds: 3)
        checks.isTrue(world.act { _, assistant, _ in assistant.files.isEmpty }, "something was sent")
        front.sendDraft(compressTooLarge: true)
        await done(front)
        hop.run()
        let got = try await received(count: 2, &checks)
        checks.equal(got.first { $0.mime == "video/mp4" }?.bytes, Array(repeating: 3, count: 4_000))
        checks.equal(got.first { $0.fileClass == .file }?.mime, "video/mp4", "a video does not travel as a plain file of type video/mp4")
        checks.equal(got.first { $0.fileClass == .photo }?.bytes, Array(repeating: 2, count: 9_000))
        try checks.done()
    }

    /// MF4. The switch is the message's: off after the message is sent, off
    /// when the last file leaves the composer, and not turned on without files.
    func testTheSwitchIsPerMessage() async throws {
        var checks = Checks()
        let (front, _) = try await pairedFront()
        front.setFullQuality(true)
        checks.isFalse(front.draftFullQuality, "the switch turned on with no file")
        front.attach(photo())
        front.setFullQuality(true)
        front.compose("caption")
        front.detach(front.draftFiles[0].id)
        checks.isFalse(front.draftFullQuality, "the switch outlived the last file")
        front.attach(photo())
        checks.isFalse(front.draftFullQuality)
        front.setFullQuality(true)
        front.sendDraft()
        checks.isFalse(front.draftFullQuality, "the switch outlived its message")
        front.attach(photo())
        checks.isFalse(front.draftFullQuality, "the next message began with the switch on")
        try checks.done()
    }

    /// MF5. `resolved`: the host never gets an original along.
    func testResolvedDropsTheOtherCopy() {
        let file = photo()
        XCTAssertNil(file.resolved(fullQuality: false)?.original)
        XCTAssertNil(file.resolved(fullQuality: true)?.original)
        XCTAssertEqual(file.resolved(fullQuality: true)?.bytes.count, 9_000)
        var big = photo()
        big.original = .tooLarge(60_000_000)
        XCTAssertNil(big.resolved(fullQuality: true))
        XCTAssertEqual(big.resolved(fullQuality: true, compressTooLarge: true)?.bytes.count, 2_000)
        XCTAssertEqual(big.resolved(fullQuality: false)?.bytes.count, 2_000)
    }
}
