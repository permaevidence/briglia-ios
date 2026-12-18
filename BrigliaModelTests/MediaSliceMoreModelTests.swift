import AVFoundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import Photos
import XCTest

/// The media slice (2026-11-30): the tests that have no old-code run
/// (their subject did not exist at the slice's base `19dafdb`; the planted
/// bugs W1-W46 are their evidence). The tests marked OLD are in MediaSliceModelTests.swift.
final class MediaSliceMoreModelTests: MediaTestCase {
    /// GL1. The look at the grace's end fires once, at its time. (Found by
    /// the UI planted bug WU2: the laboratory cannot witness it, because the
    /// relays' reconnect attempts make the screens read the state anyway.)
    func testGraceLookFiresAtTheEnd() {
        let look = GraceLook()
        let fired = expectation(description: "the look at the grace's end")
        var count = 0
        let start = Date()
        look.schedule(at: start.addingTimeInterval(0.3)) { count += 1; fired.fulfill() }
        XCTAssertTrue(look.waiting)
        wait(for: [fired], timeout: 3)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.3, "the look came before the grace's end")
        XCTAssertFalse(look.waiting)
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(count, 1)
    }
    /// GL2. A new grace's look replaces the one standing (no earlier look
    /// fires), and none (`nil`: no grace runs) leaves nothing waiting.
    func testGraceLookIsReplacedAndCancelled() {
        let look = GraceLook()
        var old = 0
        let fired = expectation(description: "the newer look")
        look.schedule(at: Date().addingTimeInterval(0.2)) { old += 1 }
        look.schedule(at: Date().addingTimeInterval(0.5)) { fired.fulfill() }
        wait(for: [fired], timeout: 3)
        XCTAssertEqual(old, 0, "a replaced look still fired")
        var cancelled = 0
        look.schedule(at: Date().addingTimeInterval(0.2)) { cancelled += 1 }
        look.schedule(at: nil) { cancelled += 1 }
        XCTAssertFalse(look.waiting)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertEqual(cancelled, 0, "a look stood after the grace ended")
    }
    /// G2. A relay up ends the grace at once; a later loss of the link is a
    /// drop (a grace of its own), and the link that stays down is offline.
    func testOnlineEndsTheGraceAndADropBeginsOne() {
        var grace = ConnectionGrace()
        grace.launched(now: at(0))
        grace.observe(online: true, now: at(2))
        XCTAssertNil(grace.until)
        XCTAssertNil(grace.refreshAt(online: true, now: at(2)))
        XCTAssertEqual(shown(grace, online: true, 2), .unknown, "online is shown as the computer's reading (none yet)")
        grace.observe(online: false, now: at(30))
        XCTAssertEqual(shown(grace, online: false, 35), .connecting, "a drop in front is not given its grace")
        XCTAssertEqual(shown(grace, online: false, 40.5), .offline(since: t0))
        // Further observations of the same down link do not prolong it.
        grace.observe(online: false, now: at(39))
        XCTAssertEqual(shown(grace, online: false, 40.5), .offline(since: t0), "a repeated observation prolonged the grace")
    }
    /// G4. An outage the user had seen ("Computer offline" shown when the
    /// app left) is not hidden on return: no grace, offline at once, gone as
    /// soon as a relay is up.
    func testSeenOutageIsNotHiddenOnReturn() {
        var grace = ConnectionGrace()
        grace.launched(now: at(0))
        XCTAssertEqual(shown(grace, online: false, 60), .offline(since: t0))
        grace.background(online: false, now: at(60))
        grace.foreground(now: at(600))
        XCTAssertEqual(shown(grace, online: false, 600.1), .offline(since: t0), "a seen outage was hidden behind \"Connecting…\"")
        XCTAssertNil(grace.refreshAt(online: false, now: at(600.1)))
        grace.observe(online: true, now: at(603))
        XCTAssertFalse(grace.connecting(online: true, now: at(603)))
        // The next return, after a good connection, has its grace again.
        grace.background(online: true, now: at(700))
        grace.foreground(now: at(800))
        XCTAssertEqual(shown(grace, online: false, 801), .connecting)
    }
    /// G5. Behind, no grace begins and none runs (no look at its end is
    /// asked for); a drop behind is not a drop in front.
    func testNothingRunsBehind() {
        var grace = ConnectionGrace()
        grace.launched(now: at(0))
        grace.observe(online: true, now: at(1))
        grace.background(online: true, now: at(5))
        grace.observe(online: false, now: at(6))
        XCTAssertNil(grace.until, "a drop behind began a grace")
        XCTAssertNil(grace.refreshAt(online: false, now: at(6)), "a look is asked for behind")
    }
    /// G7. Online always wins; the banner's condition (`isOffline`) is never
    /// true for "Connecting…".
    func testStateMapping() {
        XCTAssertEqual(RemoteMapping.assistantState(online: false, connecting: true, offlineSince: t0, status: nil, stateAt: nil), .connecting)
        XCTAssertFalse(AssistantState.connecting.isOffline)
        XCTAssertEqual(RemoteMapping.assistantState(online: true, connecting: true, offlineSince: t0, status: nil, stateAt: nil), .unknown)
        XCTAssertEqual(RemoteMapping.assistantState(online: false, connecting: false, offlineSince: t0, status: nil, stateAt: nil), .offline(since: t0))
    }
    /// MP2. A small photo with no location goes as it is (one copy).
    func testSmallPhotoGoesAsItIs() throws {
        let original = picture(width: 800, height: 600, quality: 0.7)
        XCTAssertLessThan(original.count, MediaPolicy.smallPhotoBytes)
        let file = try photo(original)
        XCTAssertEqual(file.data, original)
        XCTAssertNil(file.fullQuality)
    }
    /// MP4. When the compressed copy would not be smaller (a picture just
    /// over 1600 px, already a JPEG at a low quality), the original goes, as it is.
    func testCompressedNotSmallerSendsTheOriginal() throws {
        let original = picture(width: 1700, height: 1275, quality: 0.3)
        let file = try photo(original, name: "low.jpg", type: .jpeg)
        XCTAssertEqual(file.data, original, "a larger \"compressed\" copy was sent")
        XCTAssertNil(file.fullQuality)
        XCTAssertEqual(file.mime, "image/jpeg")
    }
    /// MP5. An animated GIF goes as it is (compressing it would keep one frame).
    func testAnimatedGIFIsKept() throws {
        // Twelve different frames (a smooth gradient, tinted differently in
        // each), so the GIF is large while one frame of it, compressed as a
        // photo (JPEG, or PNG when ImageIO says the GIF may be transparent),
        // is much smaller: without the animated rule the photo rule would
        // replace it. (The planted bug W14 escaped two earlier versions: a
        // tiny flat GIF, then one whose compressed frame was not smaller.)
        let base = CGImageSourceCreateImageAtIndex(
            CGImageSourceCreateWithData(picture(width: 1700, height: 1700, type: .png, noise: false) as CFData, nil)!, 0, nil)!
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, UTType.gif.identifier as CFString, 12, nil)!
        for index in 0..<12 {
            let context = CGContext(data: nil, width: 1700, height: 1700, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.draw(base, in: CGRect(x: 0, y: 0, width: 1700, height: 1700))
            context.setFillColor(CGColor(red: Double(index) / 12, green: 0.2, blue: 1 - Double(index) / 12, alpha: 0.35))
            context.fill(CGRect(x: 0, y: 0, width: 1700, height: 1700))
            CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.2]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let gif = output as Data
        let source = CGImageSourceCreateWithData(gif as CFData, nil)!
        let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1600,
            kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)!
        for type in [UTType.jpeg, UTType.png] {
            let encoded = NSMutableData()
            let one = CGImageDestinationCreateWithData(encoded, type.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(one, frame, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(one))
            XCTAssertLessThan(encoded.length * 2, gif.count, "precondition: one frame as \(type.identifier) is not much smaller than the GIF")
        }
        let file = try photo(gif, name: "fun.gif", type: .gif)
        XCTAssertEqual(file.data, gif)
        XCTAssertNil(file.fullQuality)
        XCTAssertEqual(file.mime, "image/gif")
    }
    /// MP6. A picture with transparency stays a PNG (JPEG has none).
    func testTransparentPictureStaysPNG() throws {
        let original = picture(width: 2400, height: 1800, type: .png, alpha: true)
        let file = try photo(original, name: "cutout.png", type: .png)
        XCTAssertEqual(file.mime, "image/png")
        XCTAssertTrue(file.name.hasSuffix(".png"))
        XCTAssertEqual(properties(file.data)[kCGImagePropertyHasAlpha] as? Bool, true)
        XCTAssertEqual(properties(file.data)[kCGImagePropertyPixelWidth] as? Int, 1600)
    }
    /// MP8. An original over the limit keeps only its compressed copy
    /// ("Full quality" says so); a single copy over the limit is refused.
    func testOriginalOverTheLimit() throws {
        let original = picture(width: 4032, height: 3024)
        MediaPolicy.limitForTesting = original.count - 1
        let file = try photo(original)
        XCTAssertEqual(file.fullQuality, .tooLarge(original.count))
        let gif = picture(width: 100, height: 100, type: .gif, noise: false)
        MediaPolicy.limitForTesting = gif.count - 1
        guard case .failure(.tooLarge) = PhotoCompression.prepare(gif, name: "a.gif", type: .gif) else {
            return XCTFail("a single copy over the limit was taken")
        }
    }
    /// MP9. What is not an image is refused as unreadable.
    func testNotAnImage() {
        guard case .failure(.unreadable) = PhotoCompression.prepare(Data("not a picture".utf8), name: "x.jpg", type: .jpeg) else {
            return XCTFail("garbage was taken as a photo")
        }
    }
    /// MV2. Cancelling a video being compressed stops it at once (well
    /// before the video's end): `.cancelled`, nothing given, and nothing
    /// left in the scratch folder.
    func testCancellingAVideoLeavesNothing() async throws {
        MediaScratch.sweep()
        let source = try await movie(seconds: 30, bitRate: 20_000_000, noisy: true)
        defer { try? FileManager.default.removeItem(at: source) }
        let copy = try scratchCopy(source)
        let started = Progressions()
        let task = Task.detached {
            await VideoCompression.prepare(movie: copy, name: "video.mov", type: .quickTimeMovie) { started.add($0) }
        }
        let deadline = Date().addingTimeInterval(30)
        while started.values.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        let cancelledAt = Date()
        task.cancel()
        let result = await task.value
        let took = Date().timeIntervalSince(cancelledAt)
        XCTAssertEqual(result, .failure(.cancelled), "a cancelled video was not cancelled: \(result)")
        XCTAssertLessThan(took, 3, "the compression went on after it was cancelled (\(took) s)")
        XCTAssertLessThan(started.values.last ?? 1, 0.9, "the whole video was compressed before the cancellation stopped it")
        XCTAssertEqual(MediaScratch.leftovers(), [], "a cancelled video left files in the scratch folder")
    }
    /// MV3. An original over the limit: the compressed copy goes, and "Full
    /// quality" offers only it; a compressed copy over the limit is refused.
    func testVideoLimits() async throws {
        MediaScratch.sweep()
        let source = try await movie(seconds: 1, bitRate: 20_000_000, grain: true)
        defer { try? FileManager.default.removeItem(at: source) }
        let original = size(source)
        MediaPolicy.limitForTesting = original - 1
        let first = await VideoCompression.prepare(movie: try scratchCopy(source), name: "video.mov", type: .quickTimeMovie) { _ in }
        guard case .success(let file) = first else { return XCTFail("refused: \(first)") }
        XCTAssertEqual(file.fullQuality, .tooLarge(original))
        MediaPolicy.limitForTesting = 1_000
        let second = await VideoCompression.prepare(movie: try scratchCopy(source), name: "video.mov", type: .quickTimeMovie) { _ in }
        XCTAssertEqual(second, .failure(.tooLarge))
        XCTAssertEqual(MediaScratch.leftovers(), [])
    }
    /// MV4. A video already smaller than its compressed copy would be goes
    /// as it is (one copy).
    func testSmallVideoGoesAsItIs() async throws {
        MediaScratch.sweep()
        let source = try await movie(seconds: 1, width: 320, height: 240, bitRate: 60_000, noisy: true, portrait: false, located: false)
        defer { try? FileManager.default.removeItem(at: source) }
        let original = try Data(contentsOf: source)
        let result = await VideoCompression.prepare(movie: try scratchCopy(source), name: "clip.mov", type: .quickTimeMovie) { _ in }
        guard case .success(let file) = result else { return XCTFail("refused: \(result)") }
        XCTAssertEqual(file.data, original, "a larger \"compressed\" video was sent")
        XCTAssertNil(file.fullQuality)
        XCTAssertEqual(file.mime, "video/quicktime")
    }
    /// MV7. A small video that carries a location goes compressed all the
    /// same (the default copy never carries a location), its original kept
    /// for "Full quality".
    func testSmallVideoWithLocationIsCompressed() async throws {
        MediaScratch.sweep()
        let source = try await movie(seconds: 1, width: 320, height: 240, bitRate: 60_000, noisy: true, portrait: false, located: true)
        defer { try? FileManager.default.removeItem(at: source) }
        let original = try Data(contentsOf: source)
        let result = await VideoCompression.prepare(movie: try scratchCopy(source), name: "clip.mov", type: .quickTimeMovie) { _ in }
        guard case .success(let file) = result else { return XCTFail("refused: \(result)") }
        XCTAssertNotEqual(file.data, original, "a small video went as it is, with its location")
        XCTAssertEqual(file.mime, "video/mp4")
        XCTAssertEqual(file.fullQuality, .original(original, name: "clip.mov", mime: "video/quicktime", dimensions: nil))
        XCTAssertEqual(MediaScratch.leftovers(), [])
    }

    /// MV8. A small MP4 whose place is in 3GPP `loci` (the only form an MP4
    /// keeps) is a located video too: it goes compressed, with no location.
    /// (Found by the planted bug W18: `loci` was not looked for.)
    func testSmallMP4WithLociIsCompressed() async throws {
        MediaScratch.sweep()
        let source = try await movie(seconds: 1, width: 320, height: 240, bitRate: 60_000, noisy: true, portrait: false, located: true, mp4: true)
        defer { try? FileManager.default.removeItem(at: source) }
        let sourceItems = try await AVURLAsset(url: source).load(.metadata)
        XCTAssertEqual(sourceItems.map { $0.identifier?.rawValue }, ["uiso/loci"], "precondition: the test MP4 has only its loci")
        let original = try Data(contentsOf: source)
        let result = await VideoCompression.prepare(movie: try scratchCopy(source), name: "clip.mp4", type: .mpeg4Movie) { _ in }
        guard case .success(let file) = result else { return XCTFail("refused: \(result)") }
        XCTAssertNotEqual(file.data, original, "a small MP4 went as it is, with its loci")
        let check = FileManager.default.temporaryDirectory.appendingPathComponent("media-check-\(UUID().uuidString).mp4")
        try file.data.write(to: check)
        defer { try? FileManager.default.removeItem(at: check) }
        let asset = AVURLAsset(url: check)
        let items = try await asset.load(.metadata) + asset.load(.commonMetadata)
        XCTAssertFalse(items.contains { $0.commonKey == .commonKeyLocation }, "the compressed MP4 carries a location")
        XCTAssertEqual(MediaScratch.leftovers(), [])
    }

    /// MV5. What is not a video is refused, and leaves nothing.
    func testNotAVideo() async throws {
        MediaScratch.sweep()
        let junk = try MediaScratch.newFile("mov")
        try Data("not a video".utf8).write(to: junk)
        let result = await VideoCompression.prepare(movie: junk, name: "x.mov", type: .quickTimeMovie) { _ in }
        XCTAssertEqual(result, .failure(.unreadable))
        XCTAssertEqual(MediaScratch.leftovers(), [])
    }
    /// MV6. The frame rule: 720p, the aspect kept, never enlarged, even sides.
    func testFrameRule() {
        XCTAssertEqual(VideoCompression.frame(for: CGSize(width: 3840, height: 2160)), CGSize(width: 1280, height: 720))
        XCTAssertEqual(VideoCompression.frame(for: CGSize(width: 1080, height: 1920)), CGSize(width: 720, height: 1280))
        XCTAssertEqual(VideoCompression.frame(for: CGSize(width: 640, height: 480)), CGSize(width: 640, height: 480))
        XCTAssertEqual(VideoCompression.frame(for: CGSize(width: 1440, height: 1080)), CGSize(width: 960, height: 720))
        XCTAssertEqual(VideoCompression.frame(for: CGSize(width: 1001, height: 1001)), CGSize(width: 720, height: 720))
    }
    /// MS1. A launch removes what an interrupted job left.
    func testSweepRemovesLeftovers() throws {
        let left = try MediaScratch.newFile("mov")
        try Data([1, 2, 3]).write(to: left)
        XCTAssertFalse(MediaScratch.leftovers().isEmpty)
        MediaScratch.sweep()
        XCTAssertEqual(MediaScratch.leftovers(), [])
    }
    /// MQ1. A file being prepared shows in its chat only; its × stops it and
    /// nothing reaches the composer; a finished one is given with its place.
    @MainActor
    func testQueueCancelAndDelivery() async throws {
        let queue = MediaQueue()
        var given: [(String, String)] = []
        let gate = Gate()
        queue.begin(name: "slow.mov", kind: .video, place: "a|1", work: { _ in
            await gate.wait()
            return Task.isCancelled ? .failure(.cancelled) : .success(PickedFile(data: Data([1]), name: "slow.mp4", mime: "video/mp4", kind: .video))
        }, deliver: { file, place in given.append((file.name, place)) })
        queue.begin(name: "quick.jpg", kind: .photo, place: "a|1", work: { _ in
            .success(PickedFile(data: Data([2]), name: "quick.jpg", mime: "image/jpeg", kind: .photo))
        }, deliver: { file, place in given.append((file.name, place)) })
        XCTAssertEqual(queue.items(in: "a|1").count, 2)
        XCTAssertEqual(queue.items(in: "a|2").count, 0, "a file being prepared shows in another chat")
        XCTAssertEqual(queue.items(in: "a|1").first?.progress, 0, "a video shows no progress bar")
        let slow = try XCTUnwrap(queue.items.first { $0.name == "slow.mov" })
        queue.cancel(slow.id)
        await gate.open()
        let deadline = Date().addingTimeInterval(5)
        while given.isEmpty || !queue.items.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(given.map(\.0), ["quick.jpg"], "a cancelled file reached the composer, or a finished one did not")
        XCTAssertEqual(given.first?.1, "a|1")
        XCTAssertTrue(queue.items.isEmpty)
    }
    /// MQ2. Changing chat stops the other chat's work; a refusal is said.
    @MainActor
    func testQueueKeepsOnlyThePlaceAndSaysRefusals() async throws {
        let queue = MediaQueue()
        let gate = Gate()
        queue.begin(name: "other.mov", kind: .video, place: "b|1", work: { _ in
            await gate.wait()
            return .failure(Task.isCancelled ? .cancelled : .unreadable)
        }, deliver: { _, _ in XCTFail("delivered") })
        queue.begin(name: "big.mov", kind: .video, place: "a|1", work: { _ in .failure(.tooLarge) }, deliver: { _, _ in })
        queue.keep(only: "a|1")
        XCTAssertTrue(queue.items(in: "b|1").isEmpty)
        await gate.open()
        let deadline = Date().addingTimeInterval(5)
        while queue.refusal == nil, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(queue.refusal, .tooLarge)
    }
    /// MQ3. A prepared file reaches the composer only in the place it was
    /// chosen in (the sample data's link: the place is the assistant's).
    @MainActor
    func testPreparedFileReachesOnlyItsPlace() {
        let store = AppStore(link: MockLink(scenario: .idle))
        let place = store.composerPlace
        let file = PickedFile(data: Data([1]), name: "a.jpg", mime: "image/jpeg", kind: .photo)
        XCTAssertFalse(store.attachPrepared(file, place: place + "-other"))
        XCTAssertTrue(store.composer.files.isEmpty)
        XCTAssertTrue(store.attachPrepared(file, place: place))
        XCTAssertEqual(store.composer.files.map(\.name), ["a.jpg"])
    }
    /// MC1. The composer's switch: offered only with an original; what the
    /// tray shows follows it; it is forgotten when the message is sent.
    @MainActor
    func testComposerSwitchOnTheSampleData() {
        let store = AppStore(link: MockLink(scenario: .idle))
        store.attach(PickedFile(data: Data(count: 10), name: "doc.pdf", mime: "application/pdf", kind: .file))
        XCTAssertFalse(store.composer.offersFullQuality, "the switch is offered for a document")
        store.attach(PickedFile(data: Data(count: 300), name: "IMG.jpg", mime: "image/jpeg", kind: .photo,
                                fullQuality: .original(Data(count: 7_000), name: "IMG.heic", mime: "image/heic", dimensions: nil)))
        store.attach(PickedFile(data: Data(count: 2_000), name: "video.mp4", mime: "video/mp4", kind: .video, fullQuality: .tooLarge(80_000_000)))
        XCTAssertTrue(store.composer.offersFullQuality)
        let photo = store.composer.files[1]
        XCTAssertEqual(photo.shown(fullQuality: false).size, 300)
        XCTAssertEqual(photo.shown(fullQuality: true).name, "IMG.heic")
        XCTAssertEqual(photo.shown(fullQuality: true).size, 7_000)
        store.composerFullQuality = true
        XCTAssertTrue(store.composer.fullQuality)
        XCTAssertTrue(store.composer.fullQualityTooLarge)
        store.sendComposed()
        XCTAssertEqual(store.composer.files.count, 3, "an original over 50 MB was sent without asking")
        store.sendComposed(compressTooLarge: true)
        XCTAssertTrue(store.composer.files.isEmpty)
        XCTAssertFalse(store.composer.fullQuality, "the switch outlived its message")
    }
    /// MW. Every new word has its Italian.
    func testMediaWordsAreInItalian() throws {
        let keys = [
            "Full quality", "Originals, larger, with their details such as location.", "Compressed, like most chat apps.",
            "Over 50 MB at full quality", "Preparing…", "Compressing… %d%%", "Cancel %@", "Too large at full quality", "Send compressed",
            "At full quality, a file is larger than 50 MB and cannot be sent. Send it compressed instead?",
            "At full quality, a file is larger than 50 MB and cannot be sent.",
            "This photo or video is larger than 50 MB even when compressed, and cannot be sent.",
            "This photo or video could not be read.", "Connecting…",
        ]
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Briglia/it.lproj/Localizable.strings")
        let table = try XCTUnwrap(NSDictionary(contentsOf: path) as? [String: String], "the Italian table cannot be read at \(path.path)")
        for key in keys {
            XCTAssertNotNil(table[key], "no Italian for \"\(key)\"")
            XCTAssertNotEqual(table[key], key, "the Italian for \"\(key)\" is the English")
        }
    }

    // MARK: - The viewer (media handling)

    /// NC1. A named copy carries the sender's name, made safe, with its
    /// type's extension when it has none (never the vault's id alone).
    func testNamedCopyNames() {
        XCTAssertEqual(NamedCopies.displayName("IMG_0001.jpg", mime: "image/jpeg"), "IMG_0001.jpg")
        XCTAssertEqual(NamedCopies.displayName("holiday", mime: "image/jpeg"), "holiday.jpeg")
        XCTAssertEqual(NamedCopies.displayName("clip", mime: "video/mp4"), "clip.mp4")
        XCTAssertEqual(NamedCopies.displayName("report", mime: "application/pdf"), "report.pdf")
        XCTAssertEqual(NamedCopies.displayName("../../etc/passwd", mime: "text/plain"), "-..-etc-passwd")
        XCTAssertFalse(NamedCopies.displayName("a/b", mime: "text/plain").contains("/"))
        XCTAssertEqual(NamedCopies.displayName(".hidden", mime: "text/plain"), "hidden.txt")
        XCTAssertEqual(NamedCopies.displayName("", mime: "application/octet-stream"), "file")
        XCTAssertEqual(NamedCopies.displayName("phone-abc", mime: "video/quicktime"), "phone-abc.mov")
        XCTAssertEqual(NamedCopies.displayName(String(repeating: "a", count: 300) + ".pdf", mime: "application/pdf"),
                       String(repeating: "a", count: 120) + ".pdf")
    }

    /// NC2. A copy is made in a folder of its own with the kept bytes; it
    /// goes with `discard` (only its own folder) and all go with `sweep`.
    func testNamedCopiesComeAndGo() throws {
        NamedCopies.sweep()
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("vault-like-\(UUID().uuidString)")
        try Data("kept bytes".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let first = try NamedCopies.make(from: source, name: "a.txt", mime: "text/plain")
        let second = try NamedCopies.make(from: source, name: "a.txt", mime: "text/plain")
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try Data(contentsOf: first), Data("kept bytes".utf8))
        XCTAssertEqual(NamedCopies.count(), 2)
        NamedCopies.discard(first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path), "a closed viewer's copy is still there")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "discard touched the vault's file")
        NamedCopies.discard(source)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "discard removed a file outside its folder")
        NamedCopies.sweep()
        XCTAssertEqual(NamedCopies.count(), 0, "the launch sweep left copies")
    }

    /// NC4. A video travels as a plain file: its type, or its name, says so.
    func testVideoIsKnownByItsType() {
        func shown(_ name: String, _ mime: String, _ kind: String?) -> FileShown {
            FileShown(name: name, mime: mime, kind: kind, size: nil, state: .notOnPhone)
        }
        XCTAssertTrue(shown("clip.mp4", "video/mp4", "file").isVideo)
        XCTAssertTrue(shown("clip.mov", "application/octet-stream", "file").isVideo)
        XCTAssertFalse(shown("notes.txt", "text/plain", "file").isVideo)
        XCTAssertFalse(shown("voice.m4a", "audio/mp4", "voice").isVideo)
        XCTAssertFalse(shown("IMG.jpg", "image/jpeg", "photo").isVideo)
    }

    /// PS1. "Save to Photos": add-only access asked only when not yet
    /// decided; a refusal is said and nothing is added; a video is added as a
    /// video; a library error is said as such.
    func testSavingToPhotos() async {
        let url = URL(fileURLWithPath: "/tmp/x.mp4")
        var asked = 0
        var added: [(URL, Bool)] = []
        var status = PHAuthorizationStatus.notDetermined
        var answer = PHAuthorizationStatus.authorized
        var fails = false
        var saving: PhotoSaving {
            PhotoSaving(status: { status }, request: { asked += 1; status = answer; return answer },
                        perform: { file, video in if fails { throw CocoaError(.fileWriteUnknown) }; added.append((file, video)) })
        }
        let first = await saving.save(url, video: true)
        XCTAssertEqual(first, .saved)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(added.map(\.1), [true], "a video was not added as a video")
        _ = await saving.save(url, video: false)
        XCTAssertEqual(asked, 1, "the permission was asked again")
        XCTAssertEqual(added.map(\.1), [true, false])
        status = .notDetermined
        answer = .denied
        let refused = await saving.save(url, video: false)
        XCTAssertEqual(refused, .denied)
        XCTAssertEqual(added.count, 2, "something was added after a refusal")
        status = .restricted
        let restricted = await saving.save(url, video: false)
        XCTAssertEqual(restricted, .denied)
        status = .authorized
        fails = true
        let failed = await saving.save(url, video: false)
        XCTAssertEqual(failed, .failed)
        XCTAssertNotEqual(PhotoSaving.words(.denied), PhotoSaving.words(.saved))
    }

    /// Not a check: the sizes reported for the coordinator (skipped unless
    /// BRIGLIA_MEDIA_MEASURE names a folder holding photo-7mb.jpg and
    /// video-1080p-60s.mp4; nothing is written there).
    func testMeasureFixtures() async throws {
        guard let folder = ProcessInfo.processInfo.environment["BRIGLIA_MEDIA_MEASURE"] else { throw XCTSkip("no measurement asked") }
        let photoURL = URL(fileURLWithPath: folder).appendingPathComponent("photo-7mb.jpg")
        let original = try Data(contentsOf: photoURL)
        let started = Date()
        let file = try photo(original, name: "IMG_0001.jpg", type: .jpeg)
        print("MEASURE photo \(original.count) -> \(file.data.count) bytes, \(file.dimensions ?? "?"), \(String(format: "%.2f", Date().timeIntervalSince(started))) s")
        MediaScratch.sweep()
        let video = URL(fileURLWithPath: folder).appendingPathComponent("video-1080p-60s.mp4")
        let copy = try scratchCopy(video)
        let begun = Date()
        let result = await VideoCompression.prepare(movie: copy, name: "video.mp4", type: .mpeg4Movie) { _ in }
        switch result {
        case .success(let out):
            print("MEASURE video \(size(video)) -> \(out.data.count) bytes, \(out.dimensions ?? "?"), full quality: \(String(describing: out.fullQuality).prefix(40)), \(String(format: "%.1f", Date().timeIntervalSince(begun))) s")
        case .failure(let refusal):
            print("MEASURE video refused: \(refusal)")
        }
        XCTAssertEqual(MediaScratch.leftovers(), [])
    }

}
