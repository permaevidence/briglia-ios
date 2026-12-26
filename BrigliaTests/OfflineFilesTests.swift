import BrigliaLink
import XCTest

/// Files too large for the relays (over 256 KB) when the phone has no
/// connection, or loses it while they are uploaded: nothing is lost, and a
/// text never goes without the files it belongs to. And what the chat says
/// about it, and how long that and its other notices stand there.
final class OfflineFilesTests: XCTestCase {
    /// Nothing listens there: a host that can't be reached.
    private static let nowhere = "http://127.0.0.1:1"
    private static let filesHere = "No connection. Your files are still here. Send them again when you're back online."
    private static let voiceHere = "No connection. Your voice note is still here. Send it again when you're back online."
    private static let empty = "This file is empty and cannot be sent."
    private static let tryAgain = "The files could not be sent. Try again."
    private static let tooLarge = "At full quality, a file is larger than 50 MB and cannot be sent."

    private var world: TestWorld!
    private var host: FakeBlobHost!
    private var phone: TestPhone!

    override func setUp() async throws {
        BlobHTTP.networkGuard = true
        world = TestWorld(clock: ManualClock())
        host = try FakeBlobHost()
        guard host.port != 0 else { throw Checks.Failed(failures: ["the fake file host did not start"]) }
    }

    override func tearDown() async throws {
        host?.release()
        await phone?.host.stop()
        phone = nil
        world = nil
        host = nil
    }

    /// A paired phone, and the interface's side of it.
    private func pair(hosts: [String]? = nil, wait: Int64 = 100) async throws -> (front: ChatFront, hop: ManualHop) {
        var files = FileConfiguration(blossom: .loopback, hosts: hosts ?? [host.base], vault: MemoryFileVault(), ledger: MemoryUploadLedger())
        files.connectionWaitMilliseconds = wait
        phone = TestPhone(world: world, realFiles: true, blobs: files)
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

    private func goOffline(_ checks: inout Checks) async {
        world.setOffline(true)
        world.dropConnections()
        await checks.eventually("offline") { await self.phone.snapshot.relaysUp == 0 }
    }

    private func goOnline(_ checks: inout Checks) async {
        world.setOffline(false)
        await checks.eventually("online") {
            await self.phone.pass(seconds: 3)
            return await self.phone.snapshot.relaysUp > 0
        }
    }

    /// Everything handed to the host's queue so far is done.
    private func done(_ front: ChatFront, _ hop: ManualHop) async {
        await withCheckedContinuation { (reply: CheckedContinuation<Void, Never>) in front.onHost { _ in reply.resume() } }
        hop.run()
    }

    private func photo(large: Bool = true) -> OutgoingFile {
        OutgoingFile(bytes: Array(repeating: 9, count: large ? 300_000 : 9_000), name: "photo.jpg", mime: "image/jpeg", fileClass: .photo)
    }

    private func voice(large: Bool = false) -> OutgoingFile {
        OutgoingFile(bytes: Array(repeating: 7, count: large ? 300_000 : 9_000), name: "voice.m4a", mime: "audio/mp4", fileClass: .voice)
    }

    private var outgoing: [ChatRow] { get async { await phone.rows.filter { $0.direction == .outgoing } } }
    private var filesThere: [LinkEnvelope.FileClass?] { world.act { _, assistant, _ in assistant.files.map(\.fileClass) } }
    private func notices(_ front: ChatFront) -> [String] { front.extras.filter { $0.kind == .notice }.map(\.text) }
    private func unsent(_ front: ChatFront) -> [String] { front.extras.filter { $0.kind == .unsent }.map(\.text) }
    private var emptyFile: OutgoingFile { OutgoingFile(bytes: [], name: "empty.txt", mime: "text/plain", fileClass: .file) }

    // MARK: No connection

    /// The photo, its text and the voice note recorded with them are back in
    /// the composer, nothing is in the chat, and the chat says why. Sent again
    /// with a connection, all of it arrives.
    func testWithoutAConnectionFilesTextAndVoiceNoteComeBack() async throws {
        var checks = Checks()
        let (front, hop) = try await pair()
        await goOffline(&checks)
        let picture = photo(), note = voice()
        front.attach(picture)
        front.compose("what is this?")
        front.record(true)
        checks.isTrue(front.finishRecording(note))
        checks.isTrue(front.draftFiles.isEmpty)
        await done(front, hop)
        checks.equal(front.draftFiles.map(\.id), [picture.id, note.id], "not everything came back")
        checks.equal(front.draft, "what is this?")
        checks.equal(notices(front), [Self.filesHere])
        let rows = await outgoing
        checks.equal(rows.count, 0, "something was stored")
        checks.isTrue(host.requests.isEmpty)

        await goOnline(&checks)
        front.sendDraft()
        await done(front, hop)
        await checks.eventually("all of it arrived") {
            await self.phone.pass(seconds: 1)
            return self.filesThere == [.photo, .voice] && self.world.texts == ["what is this?"]
        }
        try checks.done()
    }

    /// What was typed and chosen while the host still waited for a connection
    /// stays, after what came back.
    func testWhatWasAddedMeanwhileStays() async throws {
        var checks = Checks()
        let (front, hop) = try await pair()
        await goOffline(&checks)
        let first = photo(), second = photo(large: false)
        front.attach(first)
        front.compose("first")
        front.sendDraft()
        front.attach(second)
        front.compose("second")
        await done(front, hop)
        checks.equal(front.draftFiles.map(\.id), [first.id, second.id])
        checks.equal(front.draft, "first\nsecond")
        try checks.done()
    }

    /// "Send the voice note alone" while a photo waits in the composer: a long
    /// voice note comes back beside it.
    func testALongVoiceNoteComesBackBesideTheFiles() async throws {
        var checks = Checks()
        let (front, hop) = try await pair()
        await goOffline(&checks)
        let picture = photo(), note = voice(large: true)
        front.attach(picture)
        front.compose("later")
        front.record(true)
        checks.isTrue(front.finishRecording(note, voiceOnly: true))
        await done(front, hop)
        checks.equal(front.draftFiles.map(\.id), [note.id, picture.id], "the voice note is lost")
        checks.equal(front.draft, "later")
        checks.equal(notices(front), [Self.voiceHere])
        try checks.done()
    }

    /// Up to 256 KB goes through the relays: it waits as a text does.
    func testASmallFileStillWaitsForAConnection() async throws {
        var checks = Checks()
        let (front, hop) = try await pair(hosts: [Self.nowhere])
        await goOffline(&checks)
        front.attach(photo(large: false))
        front.compose("small")
        front.sendDraft()
        await done(front, hop)
        checks.isTrue(front.draftFiles.isEmpty, "a file that can wait came back")
        checks.equal(notices(front), [])
        await checks.eventually("both wait") { await self.outgoing.map(\.state) == [.queued, .queued] }
        await goOnline(&checks)
        await checks.eventually("both arrived") {
            await self.phone.pass(seconds: 3)
            return self.filesThere == [.photo] && self.world.texts == ["small"]
        }
        try checks.done()
    }

    // MARK: How long the chat says it

    /// Two photos sent one after the other without a connection: the chat says
    /// it once. It says nothing while they are on their way, and nothing any
    /// more once they were sent.
    func testTheOfflineNoticeStandsOnceAndGoesWithTheFiles() async throws {
        var checks = Checks()
        let (front, hop) = try await pair()
        await goOffline(&checks)
        front.attach(photo())
        front.sendDraft()
        front.attach(photo())
        front.sendDraft()
        await done(front, hop)
        checks.equal(front.draftFiles.count, 2)
        checks.equal(notices(front), [Self.filesHere], "the same notice stands there twice")
        front.sendDraft()
        checks.equal(notices(front), [], "\"still here\" while they are on their way")
        await done(front, hop)
        checks.equal(front.draftFiles.count, 2)
        checks.equal(notices(front), [Self.filesHere])

        await goOnline(&checks)
        front.sendDraft()
        checks.equal(notices(front), [])
        await checks.eventually("both arrived") {
            await self.phone.pass(seconds: 1)
            return self.filesThere == [.photo, .photo]
        }
        await done(front, hop)
        checks.equal(front.extras, [], "a notice stayed though the photos were sent")
        try checks.done()
    }

    /// The user removes the files instead: the notice stands while one of them
    /// is there, also when a voice note was sent without them. The same for a
    /// voice note that came back.
    func testTheOfflineNoticeGoesWithTheLastFileRemoved() async throws {
        var checks = Checks()
        let (front, hop) = try await pair()
        await goOffline(&checks)
        let first = photo(), second = photo(), note = voice(large: true)
        front.attach(first)
        front.sendDraft()
        front.attach(second)
        front.sendDraft()
        await done(front, hop)
        front.record(true)
        checks.isTrue(front.finishRecording(voice(), voiceOnly: true))
        await done(front, hop)
        checks.equal(notices(front), [Self.filesHere], "gone with a voice note, though the photos are still here")
        front.detach(second.id)
        checks.equal(front.draftFiles.map(\.id), [first.id])
        checks.equal(notices(front), [Self.filesHere], "gone though one photo is still here")
        front.compose("without it")
        front.detach(first.id)
        checks.equal(notices(front), [], "\"still here\" after the last photo was removed")
        checks.equal(front.draft, "without it")

        front.record(true)
        checks.isTrue(front.finishRecording(note))
        await done(front, hop)
        checks.equal(notices(front), [Self.voiceHere])
        front.detach(note.id)
        checks.equal(notices(front), [], "\"still here\" after the voice note was removed")
        try checks.done()
    }

    /// Without a connection in one chat while another one is open: it is said
    /// in the first one only, and what is sent in the other one leaves it.
    func testTheOfflineNoticeOfOneChatIsNotTheOthers() async throws {
        var checks = Checks()
        let (front, hop) = try await pair()
        let otherWorld = TestWorld(clock: ManualClock())
        let otherPhone = TestPhone(world: otherWorld)
        let otherHop = ManualHop()
        let open = otherPhone.front(otherHop)
        await otherPhone.host.start()
        try await otherPhone.host.pair(payload: try otherWorld.offer())
        await checks.eventually("the other chat is there") {
            let snapshot = await otherPhone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
        otherHop.run()
        await goOffline(&checks)
        front.attach(photo())
        front.sendDraft()
        open.attach(emptyFile)
        await done(front, hop)
        checks.equal(notices(front), [Self.filesHere])
        checks.equal(notices(open), [Self.empty])
        open.send("meanwhile")
        await done(open, otherHop)
        checks.equal(notices(open), [])
        checks.equal(notices(front), [Self.filesHere], "gone with a message of another chat")
        checks.equal(front.draftFiles.count, 1)
        await otherPhone.host.stop()
        try checks.done()
    }

    /// The chat was erased on the computer before the interface heard that
    /// there was no connection: the photo went with it, and the chat that came
    /// after doesn't say that it is still here.
    func testTheOfflineNoticeIsNotSaidInALaterChat() async throws {
        var checks = Checks()
        let (front, hop) = try await pair()
        let before = try XCTUnwrap(front.scope)
        await goOffline(&checks)
        hop.run()
        front.attach(photo())
        front.sendDraft()
        await withCheckedContinuation { (reply: CheckedContinuation<Void, Never>) in front.onHost { _ in reply.resume() } }
        let refusal = hop.take(hop.count - 1)
        hop.run()
        checks.equal(front.sendsInFlight, 1, "the test doesn't have the refusal")
        await goOnline(&checks)
        try world.act { _, assistant, now in try assistant.wipe(now: now) }
        await checks.eventually("another chat") {
            await self.phone.pass(seconds: 1)
            let snapshot = await self.phone.snapshot
            return snapshot.scope != nil && snapshot.scope != before && !snapshot.mustErase
        }
        hop.run()
        refusal()
        checks.isTrue(front.scope != nil && front.scope != before)
        checks.equal(front.draftFiles.count, 0)
        checks.equal(notices(front), [], "\"still here\" about a photo that is gone")
        try checks.done()
    }

    /// Every other notice stands until the host has taken a message or a file
    /// sent after it: choosing files, typing or a message that could not be
    /// stored leave it there.
    func testAnotherNoticeGoesWhenTheNextMessageWasTaken() async throws {
        var checks = Checks()
        let (front, hop) = try await pair()
        for withFile in [false, true] {
            front.attach(emptyFile)
            front.attach(emptyFile)
            checks.equal(notices(front), [Self.empty], "the same notice stands there twice")
            if withFile { front.attach(photo(large: false)) }
            front.compose("next")
            phone.chat.failNextAdds(1)
            front.sendDraft()
            await done(front, hop)
            checks.equal(notices(front), withFile ? [Self.empty, Self.tryAgain] : [Self.empty], "gone though nothing was taken (file: \(withFile))")
            if withFile { front.sendDraft() } else { front.send("next") }
            checks.isFalse(notices(front).isEmpty)
            await done(front, hop)
            checks.equal(notices(front), [], "it stayed (file: \(withFile))")
        }
        checks.equal(unsent(front), ["next"])
        try checks.done()
    }

    /// A notice that was said while a message was on its way was not read
    /// before it: it stays until the one after.
    func testANoticeSaidMeanwhileIsNotLost() async throws {
        var checks = Checks()
        let (front, hop) = try await pair()
        // The voice note goes, the video beside it is too large.
        var video = photo(large: false)
        video.original = .tooLarge(80_000_000)
        front.attach(video)
        front.setFullQuality(true)
        front.record(true)
        checks.isTrue(front.finishRecording(voice()))
        await done(front, hop)
        checks.equal(front.draftFiles.map(\.id), [video.id])
        checks.equal(notices(front), [Self.tooLarge], "gone with the voice note of the same tap")
        // The files are refused while the next text is already on its way.
        front.detach(video.id)
        front.attach(photo(large: false))
        phone.chat.failNextAdds(1)
        front.sendDraft()
        front.compose("next")
        front.sendDraft()
        await done(front, hop)
        checks.equal(front.draftFiles.count, 1)
        checks.equal(notices(front), [Self.tryAgain], "the refusal was never on the screen")
        try checks.done()
    }

    /// A text that was not sent is the user's: it stays while notices come and
    /// go around it, and a tap sends it.
    func testATextNotSentStaysWhenNoticesGo() async throws {
        var checks = Checks()
        let (front, hop) = try await pair()
        phone.chat.failNextAdds(1)
        let id = try XCTUnwrap(front.send("keep me"))
        await done(front, hop)
        checks.equal(unsent(front), ["keep me"])
        front.compose("x")
        front.compose("")
        checks.equal(unsent(front), ["keep me"], "lost by typing")
        front.attach(emptyFile)
        await goOffline(&checks)
        front.attach(photo())
        front.sendDraft()
        await done(front, hop)
        checks.equal(front.extras.map(\.text), ["keep me", Self.empty, Self.filesHere])
        front.detach(try XCTUnwrap(front.draftFiles.first?.id))
        checks.equal(front.extras.map(\.text), ["keep me", Self.empty])
        front.send("another")
        await done(front, hop)
        checks.equal(front.extras.map(\.text), ["keep me"], "lost with the notices")

        await goOnline(&checks)
        front.retry(id)
        await checks.eventually("both arrived") {
            await self.phone.pass(seconds: 1)
            return Set(self.world.texts) == ["another", "keep me"]
        }
        await done(front, hop)
        checks.equal(front.extras, [])
        try checks.done()
    }

    // MARK: The first seconds

    /// Right after the app was opened no relay is connected yet: the photo
    /// waits for the connection instead of coming back.
    func testALargeFileWaitsAMomentForTheConnection() async throws {
        var checks = Checks()
        let (front, hop) = try await pair(wait: 10_000)
        await goOffline(&checks)
        front.attach(photo())
        front.sendDraft()
        try await Task.sleep(for: .milliseconds(200))
        await goOnline(&checks)
        await done(front, hop)
        checks.isTrue(front.draftFiles.isEmpty, "it came back though the connection was there a moment later")
        checks.equal(notices(front), [])
        await checks.eventually("it arrived") {
            await self.phone.pass(seconds: 1)
            return self.filesThere == [.photo]
        }
        try checks.done()
    }

    /// The network is back, but the relay's next dial is not due: Send dials
    /// at once. (No time passes here.)
    func testSendingALargeFileDialsAtOnce() async throws {
        var checks = Checks()
        let (front, hop) = try await pair(wait: 3_000)
        await goOffline(&checks)
        world.setOffline(false)
        front.attach(photo())
        front.sendDraft()
        await done(front, hop)
        checks.isTrue(front.draftFiles.isEmpty, "the relay was not dialled")
        let up = await phone.snapshot.relaysUp
        checks.equal(up, 1)
        try checks.done()
    }

    /// The phone is online and only the computer is off: the photo is
    /// uploaded and waits for the computer, with its text.
    func testALargeFileWaitsForAComputerThatIsOff() async throws {
        var checks = Checks()
        let (front, hop) = try await pair()
        world.act { _, assistant, _ in assistant.stop() }
        front.attach(photo())
        front.compose("for later")
        front.sendDraft()
        await done(front, hop)
        checks.isTrue(front.draftFiles.isEmpty)
        await checks.eventually("uploaded and waiting") {
            await self.phone.pass(seconds: 1)
            return await self.outgoing.map(\.state) == [.queued, .queued] && self.host.count == 1
        }
        world.act { _, assistant, now in assistant.start(now: now) }
        await checks.eventually("the computer has both") {
            await self.phone.pass(seconds: 3)
            return self.filesThere == [.photo] && self.world.texts == ["for later"]
        }
        try checks.done()
    }

    // MARK: The upload breaks

    /// One file of a message could not be uploaded: its text and the other
    /// file stay too, none of them is offered for another try, and all say
    /// the same. The voice note recorded with them goes.
    func testATextNeverGoesWithoutItsFiles() async throws {
        var checks = Checks()
        _ = try await pair(hosts: [Self.nowhere])
        try await phone.host.sendFiles([photo(), photo(large: false)], caption: "what is this?", trailing: [voice()])
        await checks.eventually("the voice note arrived") {
            await self.phone.pass(seconds: 1)
            return self.filesThere == [.voice]
        }
        let rows = await outgoing
        checks.equal(rows.prefix(3).map(\.state), [.refused, .refused, .refused])
        checks.equal(rows.prefix(3).map(\.code), [ChatRow.notUploaded, ChatRow.notUploaded, ChatRow.notUploaded])
        for _ in 0..<5 { await phone.pass(seconds: 3) }
        checks.equal(world.texts, [], "the text went alone")
        checks.equal(filesThere, [.voice])
        try checks.done()
    }

    /// Without a text the files are independent: the others go.
    func testWithoutATextTheOtherFilesGo() async throws {
        var checks = Checks()
        _ = try await pair(hosts: [Self.nowhere])
        try await phone.host.sendFiles([photo(), photo(large: false)], caption: nil)
        await checks.eventually("the small one arrived") {
            await self.phone.pass(seconds: 1)
            return self.filesThere == [.photo]
        }
        let rows = await outgoing
        checks.equal(rows.first?.code, ChatRow.notUploaded)
        checks.isNil(rows.last?.code)
        try checks.done()
    }

    /// "Too large without a file host" only if a host said so, or all were
    /// reached and none took it.
    func testTooLargeIsSaidOnlyWhenAHostAnswered() async throws {
        var checks = Checks()
        var entropy = SystemEntropy()
        let sealed = try BlobCipher.seal(photo().bytes, entropy: &entropy)
        func way(_ hosts: [String]) async -> FileUpload.Way {
            await FileUpload.upload(sealed, itemID: "item", hosts: hosts, blossom: .loopback, ledger: MemoryUploadLedger(), now: { 1_800_000_000_000 })
        }
        func isUnreached(_ way: FileUpload.Way) -> Bool { if case .unreached = way { return true }; return false }
        func isRefused(_ way: FileUpload.Way) -> Bool { if case .refused = way { return true }; return false }
        let alone = await way([Self.nowhere])
        checks.isTrue(isUnreached(alone), "no host reached: \(alone)")
        host.set([.refuseUploads])
        let refused = await way([host.base])
        checks.isTrue(isRefused(refused), "the only host refused: \(refused)")
        let mixed = await way([host.base, Self.nowhere])
        checks.isTrue(isUnreached(mixed), "one refused, one not reached: \(mixed)")
        host.set([.tooLarge])
        let tooLarge = await way([host.base, Self.nowhere])
        checks.isTrue(isRefused(tooLarge), "a host said it is too large: \(tooLarge)")
        try checks.done()
    }

    /// The system ended the app during the upload: neither the photo nor its
    /// text left, and the text is not offered alone.
    func testAfterARestartDuringTheUploadTheTextIsNotOfferedAlone() async throws {
        var checks = Checks()
        _ = try await pair()
        host.set([.held])
        try await phone.host.sendFiles([photo()], caption: "what is this?")
        await checks.eventually("the upload runs") { !self.host.requests.isEmpty }
        await phone.restart()
        await checks.eventually("both say so") { await self.outgoing.map(\.code) == [ChatRow.notUploaded, ChatRow.notUploaded] }
        let caption = await outgoing.last
        do {
            try await phone.host.retry(localID: try XCTUnwrap(caption?.localID))
            checks.require(false, "the text can be sent without its photo")
        } catch PhoneHost.Refusal.notReady {}
        for _ in 0..<5 { await phone.pass(seconds: 3) }
        checks.equal(world.texts, [])
        checks.equal(filesThere, [])
        try checks.done()
    }
}
