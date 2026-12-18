import AVFoundation
import BrigliaLink
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest

/// (Build 3) a video's poster in
/// the chat: the frame shown, its direction, the duration, where it is kept
/// and when it goes, and what a slow or broken file gives (the plain row).
/// The planted bugs W91 onwards are their evidence.
final class VideoPosterModelTests: MediaTestCase {

    override func tearDown() {
        #if DEBUG
        VideoPosterMaker.posterStallForTesting = 0
        VideoPosterMaker.posterBeforeStoreForTesting = nil
        #endif
        super.tearDown()
    }

    // MARK: The rules

    /// VP-a. The frame: at 1 s; the first frame of a clip shorter than 2 s
    /// or of unknown length. The duration as chat apps write it.
    func testFrameTimeAndDurationText() {
        XCTAssertEqual(VideoPosterPolicy.frameTime(duration: nil), 0)
        XCTAssertEqual(VideoPosterPolicy.frameTime(duration: 0.6), 0)
        XCTAssertEqual(VideoPosterPolicy.frameTime(duration: 1.99), 0)
        XCTAssertEqual(VideoPosterPolicy.frameTime(duration: 2), 1)
        XCTAssertEqual(VideoPosterPolicy.frameTime(duration: 600), 1)
        XCTAssertEqual(VideoPosterPolicy.frameTime(duration: .infinity), 0)
        XCTAssertEqual(VideoPosterPolicy.durationText(0.6), "0:01")
        XCTAssertEqual(VideoPosterPolicy.durationText(7.2), "0:07")
        XCTAssertEqual(VideoPosterPolicy.durationText(65), "1:05")
        XCTAssertEqual(VideoPosterPolicy.durationText(3723), "1:02:03")
        XCTAssertEqual(VideoPosterPolicy.durationText(.nan), "0:00")
    }

    // MARK: The frame and its direction

    /// VP-b. A 3 s clip red until 0.75 s, green until 1.5 s, then blue: its
    /// poster is green (the frame at 1 s), with its duration. A 1.5 s clip of
    /// the same colours: red (its first frame).
    func testPosterShowsTheFrameAtOneSecondOrTheFirst() async throws {
        let long = try await coloured(seconds: 3)
        let short = try await coloured(seconds: 1.5)
        defer { [long, short].forEach { try? FileManager.default.removeItem(at: $0) } }
        let longPoster = try await XCTUnwrapAsync(await VideoPosterMaker.make(from: long))
        XCTAssertEqual(dominant(longPoster, at: (160, 120)), "green", "the poster of a 3 s clip is not its frame at 1 s")
        XCTAssertEqual(try XCTUnwrap(longPoster.seconds), 3, accuracy: 0.05)
        let shortPoster = try await XCTUnwrapAsync(await VideoPosterMaker.make(from: short))
        XCTAssertEqual(dominant(shortPoster, at: (160, 120)), "red", "the poster of a short clip is not its first frame")
        XCTAssertEqual(try XCTUnwrap(shortPoster.seconds), 1.5, accuracy: 0.05)
    }

    /// VP-c. A clip stored 320×240 and turned to portrait by its track (as a
    /// phone records one), its stored top-left corner red: the poster stands
    /// upright, 240×320, the red corner top right (turned a quarter clockwise,
    /// as the player shows it).
    func testPosterHonoursTheTracksTransform() async throws {
        let turned = try await coloured(seconds: 2, portrait: true, corner: true)
        defer { try? FileManager.default.removeItem(at: turned) }
        let poster = try await XCTUnwrapAsync(await VideoPosterMaker.make(from: turned))
        XCTAssertEqual(poster.width, 240, "the poster is not upright")
        XCTAssertEqual(poster.height, 320, "the poster is not upright")
        XCTAssertEqual(dominant(poster, at: (220, 30)), "red", "the stored top-left corner is not shown top right")
        XCTAssertEqual(dominant(poster, at: (20, 30)), "blue", "the top left is not the rest of the picture")
    }

    /// VP-d. The poster is a JPEG of the pixels alone: no location (the
    /// video carries one), no camera details, no orientation tag.
    func testPosterCarriesNoMetadata() async throws {
        let located = try await movie(seconds: 2, width: 640, height: 360, bitRate: 1_000_000)
        defer { try? FileManager.default.removeItem(at: located) }
        let poster = try await XCTUnwrapAsync(await VideoPosterMaker.make(from: located))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(poster.jpeg as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary], "the poster carries a location")
        XCTAssertNil(properties[kCGImagePropertyOrientation], "the poster carries an orientation tag")
        XCTAssertNil(properties[kCGImagePropertyTIFFDictionary], "the poster carries camera details")
        XCTAssertLessThanOrEqual(max(poster.width, poster.height), VideoPosterPolicy.longSide)
    }

    // MARK: Where it is kept, and when it goes

    /// VP-e. A kept video's poster is kept beside it in the vault, read back
    /// from there, and goes with an erase of its chat (all of it, or of a
    /// wipe generation before). After an erase, the poster still in memory
    /// is not shown.
    func testPosterIsKeptBesideItsVideoAndGoesWithAnErase() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("posters-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = DiskFileVault(directory: root)
        let clip = try await coloured(seconds: 2)
        defer { try? FileManager.default.removeItem(at: clip) }
        let bytes = [UInt8](try Data(contentsOf: clip))
        let scope = ChatScope(assistant: "a1", device: "d1", wipe: 3)
        try vault.keep(bytes, scope: scope, id: "row-1")
        let file = try XCTUnwrap(vault.url(scope: scope, id: "row-1"))
        let posters = VideoPosters()
        // Kept as the vault keeps it: under the row's id, with no extension.
        XCTAssertEqual(file.pathExtension, "", "precondition: a vault file has no extension")
        let made = await posters.poster(for: file, mime: "video/quicktime")
        XCTAssertNotNil(made, "no poster for a kept video")
        XCTAssertEqual(VideoPosterStore.imageURL(for: file).deletingLastPathComponent(), file.deletingLastPathComponent(),
                       "the poster is not beside its video")
        XCTAssertTrue(FileManager.default.fileExists(atPath: VideoPosterStore.imageURL(for: file).path), "the poster is not kept")
        XCTAssertEqual(VideoPosterStore.cached(for: file), made, "the kept poster does not read back")
        // A newer wipe generation's erase leaves it; one past it removes it.
        try vault.erase(assistant: "a1", before: 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: VideoPosterStore.imageURL(for: file).path))
        try vault.erase(assistant: "a1", before: 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: VideoPosterStore.imageURL(for: file).path), "the poster outlived its chat")
        XCTAssertFalse(FileManager.default.fileExists(atPath: VideoPosterStore.infoURL(for: file).path))
        let after = await posters.poster(for: file, mime: "video/quicktime")
        XCTAssertNil(after, "a poster is shown for an erased video")
        // An erase of the whole chat, too.
        try vault.keep(bytes, scope: scope, id: "row-2")
        let second = try XCTUnwrap(vault.url(scope: scope, id: "row-2"))
        let secondPoster = await posters.poster(for: second, mime: "video/quicktime")
        XCTAssertNotNil(secondPoster)
        try vault.erase(assistant: "a1", before: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: VideoPosterStore.imageURL(for: second).path))
    }

    /// VP-f. A poster made while its chat is erased (between making it and
    /// keeping it) is neither kept nor shown.
    func testPosterMadeDuringAnEraseIsNotKept() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("posters-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = DiskFileVault(directory: root)
        let clip = try await coloured(seconds: 2)
        defer { try? FileManager.default.removeItem(at: clip) }
        let scope = ChatScope(assistant: "a2", device: "d1", wipe: 1)
        try vault.keep([UInt8](try Data(contentsOf: clip)), scope: scope, id: "row-1")
        let file = try XCTUnwrap(vault.url(scope: scope, id: "row-1"))
        #if DEBUG
        VideoPosterMaker.posterBeforeStoreForTesting = { _ = try? vault.erase(assistant: "a2", before: nil) }
        #endif
        let poster = await VideoPosters().poster(for: file, mime: "video/quicktime")
        XCTAssertNil(poster, "a poster made during an erase is shown")
        XCTAssertFalse(FileManager.default.fileExists(atPath: VideoPosterStore.imageURL(for: file).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.deletingLastPathComponent().path), "the erased folder came back")
        // The store itself refuses a video that is gone, also when its folder
        // is still there (the folder's removal alone would refuse it otherwise).
        let made = try await XCTUnwrapAsync(await VideoPosterMaker.make(from: clip))
        XCTAssertFalse(VideoPosterStore.store(made, for: file), "a poster was kept for a video that is gone")
        let folder = root.appendingPathComponent("lone", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let gone = folder.appendingPathComponent("row-9")
        XCTAssertFalse(VideoPosterStore.store(made, for: gone), "a poster was kept beside a video that is not there")
        XCTAssertFalse(FileManager.default.fileExists(atPath: VideoPosterStore.imageURL(for: gone).path))
    }

    /// VP-i. A poster in memory is not shown for a video no longer there,
    /// whatever removed it (here the file alone, with no erase to empty the
    /// memory: the check of the file is its own guarantee).
    func testPosterOfAVideoNoLongerThereIsNotShown() async throws {
        let clip = try await coloured(seconds: 2)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("vault-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: clip, to: file)
        try? FileManager.default.removeItem(at: clip)
        defer {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: VideoPosterStore.imageURL(for: file))
            try? FileManager.default.removeItem(at: VideoPosterStore.infoURL(for: file))
        }
        let posters = VideoPosters()
        let first = await posters.poster(for: file, mime: "video/quicktime")
        XCTAssertNotNil(first, "precondition: a poster for the video")
        try FileManager.default.removeItem(at: file)
        let after = await posters.poster(for: file, mime: "video/quicktime")
        XCTAssertNil(after, "a poster held in memory was shown for a video no longer there")
    }

    /// VP-j. An erase empties the posters held in memory: a new video kept at
    /// the same place afterwards shows its own poster, not the erased one's.
    func testAnEraseEmptiesThePostersInMemory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("posters-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = DiskFileVault(directory: root)
        let short = try await coloured(seconds: 2)
        let long = try await coloured(seconds: 3)
        defer { [short, long].forEach { try? FileManager.default.removeItem(at: $0) } }
        let scope = ChatScope(assistant: "a3", device: "d1", wipe: 1)
        try vault.keep([UInt8](try Data(contentsOf: short)), scope: scope, id: "row-1")
        let file = try XCTUnwrap(vault.url(scope: scope, id: "row-1"))
        let posters = VideoPosters()
        let before = await posters.poster(for: file, mime: "video/quicktime")
        XCTAssertEqual(try XCTUnwrap(before?.seconds), 2, accuracy: 0.05)
        try vault.erase(assistant: "a3", before: nil)
        #if DEBUG
        let deadline = Date().addingTimeInterval(3)
        while await posters.countForTesting > 0, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        let left = await posters.countForTesting
        XCTAssertEqual(left, 0, "an erase left the posters in memory")
        #endif
        try vault.keep([UInt8](try Data(contentsOf: long)), scope: scope, id: "row-1")
        XCTAssertEqual(vault.url(scope: scope, id: "row-1"), file, "precondition: the same place")
        let after = await posters.poster(for: file, mime: "video/quicktime")
        XCTAssertEqual(try XCTUnwrap(after?.seconds), 3, accuracy: 0.05, "the erased video's poster was shown for a new one")
    }

    /// VP-k. (Codex round 1, R1) A poster begun before an erase is not kept
    /// beside what is at the same place afterwards: here the erase and a new,
    /// longer video at the same place come between making the poster and
    /// keeping it. Nothing is kept beside the new video, nothing is handed
    /// out, and the new video then gets its own poster.
    func testPosterOfAnErasedVideoIsNotKeptBesideItsReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("posters-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = DiskFileVault(directory: root)
        let short = try await coloured(seconds: 2)
        let long = try await coloured(seconds: 3)
        defer { [short, long].forEach { try? FileManager.default.removeItem(at: $0) } }
        let longBytes = [UInt8](try Data(contentsOf: long))
        let scope = ChatScope(assistant: "a4", device: "d1", wipe: 1)
        try vault.keep([UInt8](try Data(contentsOf: short)), scope: scope, id: "row-1")
        let file = try XCTUnwrap(vault.url(scope: scope, id: "row-1"))
        #if DEBUG
        VideoPosterMaker.posterBeforeStoreForTesting = {
            VideoPosterMaker.posterBeforeStoreForTesting = nil
            _ = try? vault.erase(assistant: "a4", before: nil)
            _ = try? vault.keep(longBytes, scope: scope, id: "row-1")
        }
        #endif
        let posters = VideoPosters(forgetsOnErase: false)
        let stale = await posters.poster(for: file, mime: "video/quicktime")
        XCTAssertEqual(vault.url(scope: scope, id: "row-1"), file, "precondition: the new video is at the same place")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "precondition: the new video is kept")
        XCTAssertNil(stale, "a poster begun before the erase was handed out")
        XCTAssertNil(VideoPosterStore.cached(for: file), "the erased video's poster was kept beside its replacement")
        let fresh = await posters.poster(for: file, mime: "video/quicktime")
        XCTAssertEqual(try XCTUnwrap(fresh?.seconds), 3, accuracy: 0.05, "the replacement does not show its own poster")
    }

    /// VP-l. (Codex round 1, R1) A new video kept at the same place at once
    /// after an erase shows its own poster, with nothing to empty the memory
    /// (the notice is not listened to here): the stamps alone keep the erased
    /// video's poster from being used.
    func testAReplacementAtOnceShowsItsOwnPoster() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("posters-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = DiskFileVault(directory: root)
        let short = try await coloured(seconds: 2)
        let long = try await coloured(seconds: 3)
        defer { [short, long].forEach { try? FileManager.default.removeItem(at: $0) } }
        let scope = ChatScope(assistant: "a5", device: "d1", wipe: 1)
        try vault.keep([UInt8](try Data(contentsOf: short)), scope: scope, id: "row-1")
        let file = try XCTUnwrap(vault.url(scope: scope, id: "row-1"))
        let posters = VideoPosters(forgetsOnErase: false)
        let before = await posters.poster(for: file, mime: "video/quicktime")
        XCTAssertEqual(try XCTUnwrap(before?.seconds), 2, accuracy: 0.05)
        try vault.erase(assistant: "a5", before: nil)
        try vault.keep([UInt8](try Data(contentsOf: long)), scope: scope, id: "row-1")
        XCTAssertEqual(vault.url(scope: scope, id: "row-1"), file, "precondition: the same place")
        #if DEBUG
        let held = await posters.countForTesting
        XCTAssertEqual(held, 1, "precondition: the erased video's poster is still in memory")
        #endif
        let after = await posters.poster(for: file, mime: "video/quicktime")
        XCTAssertEqual(try XCTUnwrap(after?.seconds), 3, accuracy: 0.05, "the erased video's poster was shown for a new one")
    }

    /// VP-m. (Codex round 1, R1) Work still running when an erase begins is
    /// not used when it finishes, by the one who asked nor by one who joined
    /// it; a request after the erase does not join it; and its end puts
    /// nothing in memory (a later request makes the new video's own). The old
    /// work is held after it has made the erased video's poster and before it
    /// keeps it, so a request that joined it would get that poster (the first
    /// form of this test let the old work read the new video, which hid W110).
    func testWorkFinishingAfterAnEraseIsNotUsed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("posters-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = DiskFileVault(directory: root)
        let short = try await coloured(seconds: 2)
        let long = try await coloured(seconds: 3)
        defer { [short, long].forEach { try? FileManager.default.removeItem(at: $0) } }
        let scope = ChatScope(assistant: "a6", device: "d1", wipe: 1)
        try vault.keep([UInt8](try Data(contentsOf: short)), scope: scope, id: "row-1")
        let file = try XCTUnwrap(vault.url(scope: scope, id: "row-1"))
        let posters = VideoPosters(forgetsOnErase: false)
        #if DEBUG
        let reached = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        VideoPosterMaker.posterBeforeStoreForTesting = {
            // Once: the old work only (the new video's own work passes).
            VideoPosterMaker.posterBeforeStoreForTesting = nil
            reached.signal()
            _ = release.wait(timeout: .now() + 20)
        }
        async let asked = posters.poster(for: file, mime: "video/quicktime")
        let held = await Task.detached { reached.wait(timeout: .now() + 20) == .success }.value
        XCTAssertTrue(held, "precondition: the old work made its poster")
        async let joined = posters.poster(for: file, mime: "video/quicktime")
        try await Task.sleep(nanoseconds: 300_000_000)
        try vault.erase(assistant: "a6", before: nil)
        try vault.keep([UInt8](try Data(contentsOf: long)), scope: scope, id: "row-1")
        // Asked after the erase, while the old work is held: its own work.
        async let afterErase = posters.poster(for: file, mime: "video/quicktime")
        try await Task.sleep(nanoseconds: 300_000_000)
        release.signal()
        let (first, second, third) = await (asked, joined, afterErase)
        XCTAssertNil(first, "work running across an erase was handed to the one who asked")
        XCTAssertNil(second, "work running across an erase was handed to one who joined it")
        XCTAssertEqual(try XCTUnwrap(third?.seconds), 3, accuracy: 0.05, "a request after the erase joined the work begun before it")
        if let kept = VideoPosterStore.cached(for: file) {
            XCTAssertEqual(try XCTUnwrap(kept.seconds), 3, accuracy: 0.05, "the erased video's poster was kept beside the new one")
        }
        let later = await posters.poster(for: file, mime: "video/quicktime")
        XCTAssertEqual(try XCTUnwrap(later?.seconds), 3, accuracy: 0.05, "the new video does not show its own poster")
        #endif
    }

    /// VP-n. (Codex round 2, R1) The in-memory vault (a host's default, and
    /// tests'): its erase removes the temporary copy a URL pointed at and the
    /// posters made beside it, so neither a URL still held nor a file kept
    /// later at the same place reads the erased video's poster, for the same
    /// poster actor or a fresh one.
    func testMemoryVaultEraseTakesItsCopiesAndPosters() async throws {
        let vault = MemoryFileVault()
        let short = try await coloured(seconds: 2)
        let long = try await coloured(seconds: 3)
        defer { [short, long].forEach { try? FileManager.default.removeItem(at: $0) } }
        let scope = ChatScope(assistant: "a7-\(UUID().uuidString.prefix(8))", device: "d1", wipe: 1)
        try vault.keep([UInt8](try Data(contentsOf: short)), scope: scope, id: "row-1")
        let file = try XCTUnwrap(vault.url(scope: scope, id: "row-1"))
        defer { VaultSidecars.suffixes.forEach { try? FileManager.default.removeItem(atPath: file.path + $0) }; try? FileManager.default.removeItem(at: file) }
        let posters = VideoPosters(forgetsOnErase: false)
        let before = await posters.poster(for: file, mime: "video/quicktime")
        XCTAssertEqual(try XCTUnwrap(before?.seconds), 2, accuracy: 0.05)
        XCTAssertNotNil(VideoPosterStore.cached(for: file), "precondition: the poster is kept beside the copy")
        try vault.erase(assistant: scope.assistant, before: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "the in-memory vault's copy outlived its erase")
        XCTAssertNil(VideoPosterStore.cached(for: file), "the poster beside the copy outlived its erase")
        XCTAssertNil(vault.url(scope: scope, id: "row-1"), "a URL is given for an erased file")
        let retained = await posters.poster(for: file, mime: "video/quicktime")
        XCTAssertNil(retained, "a poster was shown through a URL held from before the erase")
        try vault.keep([UInt8](try Data(contentsOf: long)), scope: scope, id: "row-1")
        let again = try XCTUnwrap(vault.url(scope: scope, id: "row-1"))
        XCTAssertEqual(again, file, "precondition: the same place")
        let fresh = await VideoPosters(forgetsOnErase: false).poster(for: again, mime: "video/quicktime")
        XCTAssertEqual(try XCTUnwrap(fresh?.seconds), 3, accuracy: 0.05, "a fresh poster actor showed the erased video's poster")
        let same = await posters.poster(for: again, mime: "video/quicktime")
        XCTAssertEqual(try XCTUnwrap(same?.seconds), 3, accuracy: 0.05, "the erased video's poster was shown for a new one")
    }

    // MARK: A slow or broken file

    /// VP-g. No poster (the plain row) for a file that is not a video, for
    /// audio alone, and for a file slower than the limit; the slow one gives
    /// up within the limit, not after the stall.
    func testNoPosterForABrokenOrSlowFile() async throws {
        let broken = FileManager.default.temporaryDirectory.appendingPathComponent("broken-\(UUID().uuidString).mp4")
        try Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: broken)
        defer { try? FileManager.default.removeItem(at: broken) }
        let brokenPoster = await VideoPosterMaker.make(from: broken)
        XCTAssertNil(brokenPoster, "a broken file has a poster")
        let speech = try speechLike(seconds: 1, rate: 16_000)
        defer { try? FileManager.default.removeItem(at: speech) }
        let audioPoster = await VideoPosterMaker.make(from: speech)
        XCTAssertNil(audioPoster, "audio alone has a poster")
        let clip = try await coloured(seconds: 2)
        defer { try? FileManager.default.removeItem(at: clip) }
        #if DEBUG
        VideoPosterMaker.posterStallForTesting = 3
        #endif
        let started = Date()
        let slow = await VideoPosterMaker.make(from: clip, timeLimit: 0.5)
        XCTAssertNil(slow, "a file slower than the limit has a poster")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "the chat waited past the limit for a slow file")
        // The shared posters remember the failure (not tried again on every redraw).
        let posters = VideoPosters()
        let first = await posters.poster(for: broken)
        let again = await posters.poster(for: broken)
        XCTAssertNil(first)
        XCTAssertNil(again)
    }

    // MARK: The composer's thumbnail

    /// VP-h. A video being prepared hands its tray thumbnail before it is
    /// compressed, and the ready file carries it; the copy that leaves never
    /// does (nothing new goes over the link).
    func testTrayThumbnailStaysOnThePhone() async throws {
        let clip = try await coloured(seconds: 2)
        let copy = try scratchCopy(clip)
        defer { try? FileManager.default.removeItem(at: clip) }
        let handed = Box()
        let result = await MediaPosterSink.$current.withValue({ data in handed.set(data) }) {
            await VideoCompression.prepare(movie: copy, name: "clip.mov", type: .quickTimeMovie, progress: { _ in })
        }
        guard case .success(let file) = result else { return XCTFail("the clip was not prepared: \(result)") }
        let thumbnail = try XCTUnwrap(handed.get(), "no thumbnail was handed to the tray")
        XCTAssertEqual(file.poster, thumbnail, "the ready file does not carry its thumbnail")
        let image = try XCTUnwrap(UIImage(data: thumbnail))
        XCTAssertLessThanOrEqual(max(image.size.width, image.size.height) * image.scale, CGFloat(VideoPosterPolicy.trayLongSide))
        let outgoing = OutgoingFile(bytes: [UInt8](file.data), name: file.name, mime: file.mime, fileClass: .file, poster: thumbnail)
        XCTAssertNil(outgoing.resolved(fullQuality: false)?.poster, "the thumbnail would leave with the file")
        XCTAssertNil(outgoing.resolved(fullQuality: true)?.poster, "the thumbnail would leave with the file")
    }

    // MARK: Helpers

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Data?
        func set(_ data: Data) { lock.withLock { value = data } }
        func get() -> Data? { lock.withLock { value } }
    }

    private func XCTUnwrapAsync<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
        try XCTUnwrap(value, file: file, line: line)
    }

    /// 320×240 at 30 fps: red until 0.75 s, green until 1.5 s, then blue
    /// (`corner`: blue throughout, the stored top-left 80×60 red);
    /// `portrait`: turned a quarter clockwise by its track.
    private func coloured(seconds: Double, portrait: Bool = false, corner: Bool = false) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("poster-\(UUID().uuidString).mov")
        let width = 320, height = 240
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        if portrait { input.transform = CGAffineTransform(rotationAngle: .pi / 2).translatedBy(x: 0, y: -CGFloat(height)) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<Int(seconds * 30) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(pixels)
            let time = Double(frame) / 30
            // BGRA
            let colour: (UInt8, UInt8, UInt8) = corner ? (255, 0, 0) : time < 0.75 ? (0, 0, 255) : time < 1.5 ? (0, 255, 0) : (255, 0, 0)
            for y in 0..<height {
                for x in 0..<width {
                    let red = corner && x < 80 && y < 60
                    let p = base + y * row + x * 4
                    p[0] = red ? 0 : colour.0
                    p[1] = red ? 0 : colour.1
                    p[2] = red ? 255 : colour.2
                    p[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    /// "red", "green", "blue" or "mixed": the poster's colour at (x, y), rows from the top.
    private func dominant(_ poster: VideoPoster, at point: (Int, Int)) -> String {
        guard let source = CGImageSourceCreateWithData(poster.jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return "unreadable" }
        let width = image.width, height = image.height
        guard point.0 < width, point.1 < height else { return "outside" }
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        buffer.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        let i = (point.1 * width + point.0) * 4
        let (r, g, b) = (Int(buffer[i]), Int(buffer[i + 1]), Int(buffer[i + 2]))
        if r > 150, g < 100, b < 100 { return "red" }
        if g > 150, r < 100, b < 100 { return "green" }
        if b > 150, r < 100, g < 100 { return "blue" }
        return "mixed(\(r),\(g),\(b))"
    }
}
