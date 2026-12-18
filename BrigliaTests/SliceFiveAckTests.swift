import BrigliaLink
import XCTest

/// The app's fifth slice: the old-code witness of the interim
/// acknowledgement. Until this slice a file of the assistant's stream was
/// stored as a row without its bytes and acknowledged at once ("stored
/// without bytes", slices 1–4). S10 requires that it is acknowledged only
/// once it was fetched, its hash checked, decrypted and kept. These tests
/// use nothing but what the old product had, so they also run on it
/// (`-D OLDCODE`, `tools`' old-code harness), where they fail.
final class SliceFiveAckTests: XCTestCase {
    private func phone(_ world: TestWorld) -> TestPhone {
        #if OLDCODE
        return TestPhone(world: world, realFiles: true)
        #else
        var files = FileConfiguration(blossom: .loopback, hosts: [], vault: MemoryFileVault())
        files.fetchRetryMilliseconds = [1_000]
        return TestPhone(world: world, realFiles: true, blobs: files)
        #endif
    }

    /// A1. While the file's host has not answered, neither the file nor a
    /// text after it is acknowledged; once it answers, both are.
    func testFileIsNotAcknowledgedWhileItsHostHoldsIt() async throws {
        var checks = Checks()
        let world = TestWorld(clock: ManualClock())
        let blobs = try FakeBlobHost()
        let phone = phone(world)
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await checks.eventually("paired and reconciled") {
            let snapshot = await phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        blobs.set([.held])
        var entropy = SystemEntropy()
        let sealed = try BlobCipher.seal(Array("held file".utf8), entropy: &entropy)
        let description = BlobCipher.description(of: sealed, url: blobs.put(sealed.stored), mimeType: "text/plain")
        try world.act { _, assistant, now in
            try assistant.postFile(description, name: "held.txt", fileClass: .file, now: now)
            try assistant.post("after the file", now: now)
        }
        await checks.eventually("both rows are stored") {
            await phone.pass(seconds: 1)
            return await phone.rows.filter { $0.direction == .incoming }.count >= 2
        }
        let rows = await phone.rows.filter { $0.direction == .incoming }
        let file = try XCTUnwrap(rows.first { $0.kind == .file }?.number)
        for _ in 0..<5 { await phone.pass(seconds: 1) }
        let early = world.device?.acknowledged ?? 0
        checks.lessThan(early, file, "a file was acknowledged before it was fetched, checked and kept (the interim acknowledgement)")
        blobs.release()
        #if !OLDCODE
        let last = try XCTUnwrap(rows.compactMap(\.number).max())
        await checks.eventually("acknowledged once kept") {
            await phone.pass(seconds: 1)
            return (world.device?.acknowledged ?? 0) >= last
        }
        #endif
        await phone.host.stop()
        try checks.done()
    }

    /// A2. A file whose host says it is not there is not acknowledged (the
    /// computer may upload it again).
    func testGoneFileIsNotAcknowledged() async throws {
        var checks = Checks()
        let world = TestWorld(clock: ManualClock())
        let blobs = try FakeBlobHost()
        blobs.set([.gone])
        let phone = phone(world)
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await checks.eventually("paired and reconciled") {
            let snapshot = await phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        var entropy = SystemEntropy()
        let sealed = try BlobCipher.seal(Array("gone file".utf8), entropy: &entropy)
        let description = BlobCipher.description(of: sealed, url: blobs.base + "/" + sealed.storedSHA256, mimeType: "text/plain")
        try world.act { _, assistant, now in try assistant.postFile(description, name: "gone.txt", fileClass: .file, now: now) }
        await checks.eventually("the row is stored") {
            await phone.pass(seconds: 1)
            return await phone.rows.contains { $0.kind == .file }
        }
        let fileRow = await phone.rows.first { $0.kind == .file }
        let file = try XCTUnwrap(fileRow?.number)
        for _ in 0..<5 { await phone.pass(seconds: 2) }
        let acknowledged = world.device?.acknowledged ?? 0
        checks.lessThan(acknowledged, file, "a file that is not on its host was acknowledged")
        await phone.host.stop()
        try checks.done()
    }
}
