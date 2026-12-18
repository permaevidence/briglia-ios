import AVFoundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest

/// The media slice (2026-11-30): photos and videos compressed by default,
/// "Full quality" per message, and the quiet "Connecting…" while the phone
/// reconnects. These are the tests marked OLD: they also run on the product
/// as it was at `19dafdb` (with -D OLDCODE_MEDIA, against the shims at the
/// end of MediaTestSupport.swift, which say what that code did) and fail
/// there. The others are in MediaSliceMoreModelTests.swift.
final class MediaSliceModelTests: MediaTestCase {
    /// G1 (OLD). After launch, "Connecting…" for the grace period, then
    /// "Computer offline" (and the banner) if no relay came up.
    func testLaunchShowsConnectingThenOffline() {
        var grace = ConnectionGrace()
        grace.launched(now: at(0))
        XCTAssertEqual(ConnectionGrace.seconds, 10)
        XCTAssertTrue(isConnecting(shown(grace, online: false, 0.5)), "launch did not show \"Connecting…\"")
        XCTAssertFalse(shown(grace, online: false, 9.9).isOffline, "the banner shows within the grace period")
        XCTAssertTrue(isOfflineState(shown(grace, online: false, 10.1)), "a link still down after the grace is not shown offline")
        XCTAssertEqual(grace.refreshAt(online: false, now: at(1)), at(10), "no look at the grace's end is asked for")
        XCTAssertNil(grace.refreshAt(online: false, now: at(10.1)))
    }
    /// G3 (OLD). Back in front after the app left while all was well (or
    /// within a grace): a new grace, so the reconnection is "Connecting…".
    func testReturnToFrontBeginsAGrace() {
        var grace = ConnectionGrace()
        grace.launched(now: at(0))
        grace.observe(online: true, now: at(1))
        grace.background(online: true, now: at(100))
        grace.observe(online: false, now: at(101))   // the system closes the sockets behind
        grace.foreground(now: at(4_000))
        XCTAssertTrue(isConnecting(shown(grace, online: false, 4_001)), "the return showed \"Computer offline\" while reconnecting")
        XCTAssertTrue(isOfflineState(shown(grace, online: false, 4_010.5)))
    }
    /// G6 (OLD). The app goes behind in the middle of a grace: nothing stale
    /// (no grace runs behind; what the system's picture keeps is
    /// "Connecting…", since no outage was shown), and the return begins a
    /// full grace of its own, which ends as any other.
    func testBackgroundMidGraceLeavesNothingStale() {
        var grace = ConnectionGrace()
        grace.launched(now: at(0))
        grace.background(online: false, now: at(3))
        XCTAssertNil(grace.until)
        XCTAssertNil(grace.refreshAt(online: false, now: at(3)))
        XCTAssertTrue(isConnecting(shown(grace, online: false, 3.5)))
        grace.foreground(now: at(50))
        XCTAssertEqual(grace.until, at(60))
        XCTAssertTrue(isConnecting(shown(grace, online: false, 55)))
        XCTAssertTrue(isOfflineState(shown(grace, online: false, 60.1)), "a stale \"Connecting…\" after the return's grace")
    }
    /// MP1 (OLD). A large photo (4032×3024, turned by its EXIF orientation,
    /// with a location and the camera's details) goes compressed: 1200×1600
    /// (the orientation applied to the pixels), JPEG, no orientation tag, no
    /// location, no camera details; the original is kept for "Full quality".
    func testLargePhotoIsCompressedTurnedAndStripped() throws {
        let original = picture(width: 4032, height: 3024, orientation: 6, located: true)
        XCTAssertNotNil(properties(original)[kCGImagePropertyGPSDictionary])
        let file = try photo(original)
        let shown = properties(file.data)
        XCTAssertEqual(shown[kCGImagePropertyPixelWidth] as? Int, 1200)
        XCTAssertEqual(shown[kCGImagePropertyPixelHeight] as? Int, 1600)
        XCTAssertEqual(file.dimensions, "1200x1600")
        XCTAssertNil(shown[kCGImagePropertyOrientation], "the compressed copy still carries an orientation tag")
        XCTAssertNil(shown[kCGImagePropertyGPSDictionary], "the compressed copy carries the location")
        XCTAssertNil(shown[kCGImagePropertyTIFFDictionary], "the compressed copy carries the camera's details")
        XCTAssertEqual(file.mime, "image/jpeg")
        XCTAssertLessThan(file.data.count, original.count / 4)
        guard case .original(let kept, let name, let mime, let dimensions)? = file.fullQuality else {
            return XCTFail("no original for \"Full quality\"")
        }
        XCTAssertEqual(kept, original, "the original is not the user's bytes")
        XCTAssertEqual(name, "IMG_0001.jpg")
        XCTAssertEqual(mime, "image/jpeg")
        XCTAssertEqual(dimensions, "3024x4032")
    }
    /// MP3 (OLD). A small photo WITH a location is re-encoded all the same:
    /// the default copy never carries a location; the original stays for
    /// "Full quality".
    func testSmallPhotoWithLocationIsStripped() throws {
        let original = picture(width: 800, height: 600, quality: 0.7, located: true)
        let file = try photo(original)
        XCTAssertNil(properties(file.data)[kCGImagePropertyGPSDictionary], "the default copy carries the location")
        XCTAssertNotNil(file.fullQuality)
        XCTAssertEqual(properties(file.data)[kCGImagePropertyPixelWidth] as? Int, 800, "a small photo was resized")
    }
    /// MP7 (OLD). A camera photo (a UIImage turned by its orientation)
    /// follows the same rule: 1200×1600 upright, the original kept.
    func testCameraPhotoFollowsTheSameRule() throws {
        let source = CGImageSourceCreateWithData(picture(width: 4032, height: 3024) as CFData, nil)!
        let image = UIImage(cgImage: CGImageSourceCreateImageAtIndex(source, 0, nil)!, scale: 1, orientation: .right)
        guard case .success(let file) = PhotoCompression.prepare(image) else { return XCTFail("the camera photo was refused") }
        XCTAssertEqual(properties(file.data)[kCGImagePropertyPixelWidth] as? Int, 1200)
        XCTAssertEqual(properties(file.data)[kCGImagePropertyPixelHeight] as? Int, 1600)
        XCTAssertNotNil(file.fullQuality, "the camera photo has no original for \"Full quality\"")
    }
    /// MV1 (OLD). A video goes compressed: H.264 MP4, 720×1280 upright (its
    /// portrait rotation applied), smaller, with no location; the original
    /// is kept for "Full quality"; the scratch folder is left empty.
    func testVideoIsCompressedTo720pWithoutLocation() async throws {
        MediaScratch.sweep()
        let source = try await movie(seconds: 2, bitRate: 20_000_000, grain: true)
        defer { try? FileManager.default.removeItem(at: source) }
        let original = try Data(contentsOf: source)
        let copy = try scratchCopy(source)
        let seen = Progressions()
        let result = await VideoCompression.prepare(movie: copy, name: "video.mov", type: .quickTimeMovie) { seen.add($0) }
        guard case .success(let file) = result else { return XCTFail("the video was refused: \(result)") }
        XCTAssertEqual(String(describing: file.kind), "video")
        XCTAssertEqual(file.mime, "video/mp4")
        XCTAssertEqual(file.name, "video.mp4")
        XCTAssertEqual(file.dimensions, "720x1280")
        XCTAssertLessThan(file.data.count, original.count)
        XCTAssertEqual(file.fullQuality, .original(original, name: "video.mov", mime: "video/quicktime", dimensions: nil))
        XCTAssertTrue(seen.values.contains { $0 > 0 && $0 < 1 }, "no progress was reported: \(seen.values.prefix(5))")
        XCTAssertEqual(seen.values.last, 1)
        // What was sent, as the computer will read it.
        let check = FileManager.default.temporaryDirectory.appendingPathComponent("media-check-\(UUID().uuidString).mp4")
        try file.data.write(to: check)
        defer { try? FileManager.default.removeItem(at: check) }
        let asset = AVURLAsset(url: check)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let natural = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        XCTAssertEqual(natural, CGSize(width: 720, height: 1280), "the picture is not upright at 720p")
        XCTAssertTrue(transform.isIdentity)
        let formats = try await track.load(.formatDescriptions)
        XCTAssertEqual(formats.first.map { CMFormatDescriptionGetMediaSubType($0) }, kCMVideoCodecType_H264)
        // Every form of a place (QuickTime's, its user data, an MP4's 3GPP
        // `loci`) has the common key "location".
        let metadata = try await asset.load(.metadata) + asset.load(.commonMetadata)
        XCTAssertFalse(metadata.contains { $0.commonKey == .commonKeyLocation }, "the compressed video carries the location")
        let sourceItems = try await AVURLAsset(url: source).load(.metadata)
        XCTAssertTrue(sourceItems.contains { $0.identifier == .quickTimeUserDataLocationISO6709 }, "precondition: the test video has its user-data location")
        XCTAssertEqual(MediaScratch.leftovers(), [], "the scratch folder is not empty after a video")
    }
    /// VN0 (OLD). A voice note is
    /// Ogg Opus, the size of a WhatsApp one: a minute of speech is at most
    /// about 150 KB (the old AAC note: 271 KB for the same minute, measured here on the old code).
    func testVoiceNoteIsOggOpusTheSizeOfWhatsApp() throws {
        let recording = try speechLike(seconds: 60)
        defer { try? FileManager.default.removeItem(at: recording) }
        let note = try XCTUnwrap(VoiceCoding.note(encoding: recording), "the recording gave no voice note")
        XCTAssertEqual(note.name, "voice.ogg")
        XCTAssertEqual(note.mime, "audio/ogg")
        XCTAssertEqual(String(describing: note.kind), "voice")
        XCTAssertTrue(note.data.starts(with: Array("OggS".utf8)), "the voice note is not an Ogg file")
        XCTAssertLessThanOrEqual(note.data.count, 150_000, "a minute of speech is \(note.data.count) bytes")
        XCTAssertGreaterThan(note.data.count, 60_000, "a minute of speech is too small to be speech: \(note.data.count) bytes")
    }
}
