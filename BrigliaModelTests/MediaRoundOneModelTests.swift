import AVFoundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest

/// (Media slice, Codex round 1) the corrections R1–R8 of the first review,
/// each with its regression. New subjects: the planted bugs W64 onwards are
/// their evidence.
final class MediaRoundOneModelTests: MediaTestCase {

    override func tearDown() {
        MediaPolicy.compressionFailsForTesting = false
        VideoCompression.faultsForTesting = nil
        super.tearDown()
    }

    // MARK: R1 — one 50 MB, the transport's

    /// R1a. A photo whose original is exactly 50,000,000 bytes keeps it for
    /// "Full quality"; one byte more is "too large" (the compressed copy is
    /// offered instead). The file is a small PNG padded after its end, which
    /// ImageIO reads as the picture.
    func testPhotoOriginalLimitIsTheTransports() throws {
        XCTAssertEqual(PickedFile.maximumBytes, 50_000_000)
        let picture = self.picture(width: 1200, height: 900, type: .png)
        for (size, fits) in [(50_000_000, true), (50_000_001, false)] {
            var data = picture
            data.append(Data(count: size - picture.count))
            let file = try photo(data, name: "big.png", type: .png)
            XCTAssertLessThan(file.data.count, 5_000_000)
            if fits {
                XCTAssertEqual(file.fullQuality, .original(data, name: "big.png", mime: "image/png", dimensions: "1200x900"),
                               "an original of exactly 50,000,000 bytes is not kept for Full quality")
            } else {
                XCTAssertEqual(file.fullQuality, .tooLarge(size), "an original over 50,000,000 bytes is offered to Full quality")
            }
        }
    }

    // MARK: R2 — a picked or recorded file goes to the chat it began in

    @MainActor
    private func liveStore() -> (AppStore, MockLink, String) {
        let link = MockLink(scenario: .idle)
        let store = AppStore(link: link, isLive: true)
        let id = store.currentID
        link.chatIDsForTesting[id] = "pairing-1/w1"
        return (store, link, id)
    }

    private func smallPhoto() -> PickedFile {
        PickedFile(data: Data(repeating: 1, count: 1_000), name: "a.jpg", mime: "image/jpeg", kind: .photo)
    }

    /// Waits until nothing is being prepared for `origin` (its work and its
    /// delivery done), then a little more.
    @MainActor
    private func settle(_ store: AppStore, _ origin: String) async {
        for _ in 0..<300 where !store.media.items(in: origin).isEmpty {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    /// R2a. A photo being prepared when the chat is deleted here ("Delete
    /// this chat": no pairing or wipe changes) is not given to the composer.
    @MainActor
    func testDeletionDropsAPendingPreparation() async {
        let (store, link, id) = liveStore()
        let gate = Gate()
        let file = smallPhoto()
        let origin = store.beginPicking()
        XCTAssertTrue(store.prepare(name: "a.jpg", kind: .photo, origin: origin) { _ in
            await gate.wait()
            return .success(file)
        })
        link.composerGenerationsForTesting[id] = 1
        await gate.open()
        await settle(store, origin)
        XCTAssertTrue(store.composer.files.isEmpty, "a photo chosen before the chat was deleted reached the composer after it")
    }

    /// R2b. The same for a wipe (the pairing's chat changes).
    @MainActor
    func testWipeDropsAPendingPreparation() async {
        let (store, link, id) = liveStore()
        let gate = Gate()
        let file = smallPhoto()
        let origin = store.beginPicking()
        XCTAssertTrue(store.prepare(name: "a.jpg", kind: .photo, origin: origin) { _ in
            await gate.wait()
            return .success(file)
        })
        link.chatIDsForTesting[id] = "pairing-1/w2"
        await gate.open()
        await settle(store, origin)
        XCTAssertTrue(store.composer.files.isEmpty, "a photo chosen before the wipe reached the new chat")
    }

    /// R2c. The picker's (or the camera's) result is for the chat it was
    /// opened in: once that chat is left, nothing is begun.
    @MainActor
    func testPickerResultForAChatLeftIsDropped() async {
        let (store, link, id) = liveStore()
        let origin = store.beginPicking()
        link.chatIDsForTesting[id] = "pairing-1/w2"
        let file = smallPhoto()
        XCTAssertFalse(store.prepare(name: "a.jpg", kind: .photo, origin: origin) { _ in .success(file) },
                       "the picker's result was taken for a chat other than the one it was opened in")
        await settle(store, origin)
        XCTAssertTrue(store.composer.files.isEmpty)
        // In the chat it was opened in, it is taken.
        let fresh = store.beginPicking()
        XCTAssertTrue(store.prepare(name: "a.jpg", kind: .photo, origin: fresh) { _ in .success(file) })
        await settle(store, fresh)
        XCTAssertEqual(store.composer.files.count, 1)
    }

    /// R2d. A voice note encoded after its chat changed, or after another
    /// recording began, is not sent as the new recording.
    @MainActor
    func testDelayedVoiceEncodingIsDropped() {
        let (store, link, id) = liveStore()
        let note = PickedFile(data: Data(repeating: 1, count: 100), name: "voice.ogg", mime: "audio/ogg", kind: .voice)
        let first = store.beginRecording()
        link.chatIDsForTesting[id] = "pairing-1/w2"
        let second = store.beginRecording()
        let before = store.messages.count
        XCTAssertFalse(store.finishRecording(note, origin: first), "an earlier recording was sent as the new one")
        XCTAssertEqual(store.messages.count, before)
        XCTAssertTrue(store.finishRecording(note, origin: second))
        // Same chat, a second recording begun: the first is not sent either.
        let third = store.beginRecording()
        _ = store.beginRecording()
        XCTAssertFalse(store.finishRecording(note, origin: third), "a recording replaced by another was sent")
    }

    // MARK: R4 — a malformed note is refused, never trapped on

    /// Rewrites one page of an Ogg file and makes its checksum valid again.
    private func patched(_ data: Data, page: Int, _ change: (inout [UInt8], Int) -> Void) -> Data {
        var bytes = [UInt8](data)
        var offsets: [Int] = []
        var offset = 0
        while offset + 27 <= bytes.count {
            offsets.append(offset)
            let count = Int(bytes[offset + 26])
            offset += 27 + count + bytes[offset + 27..<offset + 27 + count].reduce(0) { $0 + Int($1) }
        }
        let at = page < 0 ? offsets[offsets.count + page] : offsets[page]
        change(&bytes, at)
        let count = Int(bytes[at + 26])
        let end = at + 27 + count + bytes[at + 27..<at + 27 + count].reduce(0) { $0 + Int($1) }
        for index in 22..<26 { bytes[at + index] = 0 }
        let crc = OggCRC.checksum(Array(bytes[at..<end]))
        for index in 0..<4 { bytes[at + 22 + index] = UInt8((crc >> (8 * UInt32(index))) & 0xFF) }
        return Data(bytes)
    }

    private func granule(_ value: UInt64, page: Int = -1, of data: Data) -> Data {
        patched(data, page: page) { bytes, at in
            for index in 0..<8 { bytes[at + 6 + index] = UInt8((value >> (8 * UInt64(index))) & 0xFF) }
        }
    }

    /// R4. Valid checksums, wrong numbers: each is refused (no length, not
    /// played) and nothing traps. The first is Codex's reproducer.
    func testMalformedNotesAreRefused() throws {
        let recording = try speechLike(seconds: 2, rate: 16_000)
        defer { try? FileManager.default.removeItem(at: recording) }
        let note = try VoiceCoding.encode(fileAt: recording)
        XCTAssertNotNil(OggOpusReader.duration(of: note), "precondition: the note itself is read")
        let head: (Int, UInt8) -> Data = { index, value in
            self.patched(note, page: 0) { bytes, at in bytes[at + 27 + Int(bytes[at + 26]) + index] = value }
        }
        let cases: [(String, Data)] = [
            ("a last granule position of 0x8000000000000000", granule(0x8000_0000_0000_0000, of: note)),
            ("a last granule position below the pre-skip", granule(100, of: note)),
            ("a last granule position past what the packets hold", granule(10_000_000, of: note)),
            ("a granule position of -2", granule(UInt64(bitPattern: -2), of: note)),
            ("a granule position that goes back", granule(UInt64(Int64.max), page: -2, of: note)),
            ("a header page with a granule position", granule(48_000, page: 0, of: note)),
            ("a first audio page below what its packets hold, not the last page", granule(100, page: 2, of: note)),
            ("channel mapping family 1", head(18, 1)),
            ("three channels", head(9, 3)),
            ("OpusHead version 16", head(8, 16)),
            ("a packet that is not Opus (code 3, no count)", patched(note, page: 2) { bytes, at in
                let count = Int(bytes[at + 26])
                bytes[at + 27 + count] = 0x03
                bytes[at + 27 + count + 1] = 0x00
            }),
        ]
        // A note of a single audio page (half a second): its last position
        // below the pre-skip goes back from no earlier position, so only the
        // pre-skip rule refuses it.
        let shortRecording = try speechLike(seconds: 0.5, rate: 16_000)
        defer { try? FileManager.default.removeItem(at: shortRecording) }
        let short = try VoiceCoding.encode(fileAt: shortRecording)
        let oneAudioPage = granule(100, of: short)
        for (name, data) in cases + [("a single audio page whose position is below the pre-skip", oneAudioPage)] {
            XCTAssertThrowsError(try OggOpusReader(data), "\(name) was read") { XCTAssertEqual($0 as? VoiceCodingError, .notOggOpus) }
            XCTAssertNil(OggOpusReader.duration(of: data), "\(name) has a length")
            // Played only when the reader refused it (a note the reader takes
            // already fails here; decoding it could trap and hide that).
            if (try? OggOpusReader(data)) == nil {
                XCTAssertThrowsError(try VoiceCoding.playable(data), "\(name) was played")
            }
        }
    }

    /// R4b. The longest note the app plays is 60 minutes (by its packets
    /// and its last position): a note of 30,000 packets of 120 ms (3,600 s)
    /// is read; one of 30,005 (3,600.6 s), whose packets do hold it, is
    /// refused. Neither is decoded. (Codex round 2: the earlier fixture
    /// claimed more than its packets held, which another rule refused.)
    func testSixtyMinuteLimit() throws {
        func note(_ count: Int) -> Data {
            // TOC 155: CELT 20 ms frames, code 3; 6 frames: 120 ms a packet.
            OggOpusWriter.file(packets: Array(repeating: [155, 6], count: count), preSkip: 312, inputRate: 48_000,
                               samplesPerPacket48k: 5_760, length48k: count * 5_760, serial: 7)
        }
        XCTAssertEqual(OggOpusReader.maximumSeconds, 3_600)
        let longest = try OggOpusReader(note(30_000))
        XCTAssertEqual(longest.duration, 3_600 - 312.0 / 48_000, accuracy: 0.001)
        XCTAssertThrowsError(try OggOpusReader(note(30_005)), "a note over 60 minutes was read")
    }

    /// R4d. (Build 3, Codex round 3's note) a first audio page below what its
    /// packets hold is read as end-trimmed only when it IS the stream's last
    /// page, flagged as its end; equal positions are not enough. Codex's
    /// counterexample (the libopus 20 ms note, both audio pages at 24,000,
    /// the first not flagged as the end) is refused; a single audio page
    /// trimmed at its end and flagged is read from 0; the same page without
    /// the flag is refused.
    func testTrimmedFirstPageMustBeTheFlaggedLastPage() throws {
        let note = OpusFixtures.note(20)
        XCTAssertNotNil(OggOpusReader.duration(of: note), "precondition: the note itself is read")
        let equal = granule(24_000, page: -1, of: granule(24_000, page: 2, of: note))
        XCTAssertThrowsError(try OggOpusReader(equal), "two pages of equal position were taken for one") {
            XCTAssertEqual($0 as? VoiceCodingError, .notOggOpus)
        }
        XCTAssertNil(OggOpusReader.duration(of: equal))
        // One audio page (half a second), its end trimmed: read, from 0.
        let recording = try speechLike(seconds: 0.5, rate: 16_000)
        defer { try? FileManager.default.removeItem(at: recording) }
        let short = try VoiceCoding.encode(fileAt: recording)
        let reader = try OggOpusReader(short)
        let trimmedTo = Int64(reader.preSkip) + 12_000
        XCTAssertLessThan(trimmedTo, reader.packetSamples48k.reduce(Int64(0)) { $0 + Int64($1) }, "precondition: a trim")
        let trimmed = granule(UInt64(trimmedTo), of: short)
        let read = try OggOpusReader(trimmed)
        XCTAssertEqual(read.startGranule, 0)
        XCTAssertEqual(read.length48k, 12_000)
        // The same page, not flagged as the end: refused.
        let unflagged = patched(trimmed, page: -1) { bytes, at in bytes[at + 5] &= ~UInt8(0x04) }
        XCTAssertThrowsError(try OggOpusReader(unflagged), "an unflagged page was taken for the last") {
            XCTAssertEqual($0 as? VoiceCodingError, .notOggOpus)
        }
    }

    /// R4c. A valid note that starts at a position other than 0 (RFC 7845
    /// §4: a cropped stream): the libopus note with 48,000 added to its
    /// audio pages' positions is read, one second long, and decodes whole.
    /// (Codex round 2's reproducer; ffmpeg decodes it to 16,000 samples.)
    func testNoteStartingAboveZeroIsRead() throws {
        let original = OpusFixtures.note(20)
        var shifted = original
        for page in [2, 3] {
            shifted = patched(shifted, page: page) { bytes, at in
                var value: UInt64 = (0..<8).reduce(0) { $0 | UInt64(bytes[at + 6 + $1]) << (8 * UInt64($1)) }
                value += 48_000
                for index in 0..<8 { bytes[at + 6 + index] = UInt8((value >> (8 * UInt64(index))) & 0xFF) }
            }
        }
        let reader = try OggOpusReader(shifted)
        XCTAssertEqual(reader.startGranule, 48_000)
        XCTAssertEqual(reader.duration, 1, accuracy: 0.000_1)
        XCTAssertEqual(try VoiceCoding.decode(shifted).frameLength, 16_000, "the note starting above zero did not decode whole")
        XCTAssertEqual(try OggOpusReader(original).startGranule, 0)
    }

    /// Q8. OpusHead's output gain is applied: +6.02 dB doubles the sound.
    func testOutputGainIsApplied() throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let tone = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000)!
        tone.frameLength = 16_000
        for i in 0..<16_000 { tone.floatChannelData![0][i] = Float(0.2 * sin(2 * .pi * 440 * Double(i) / 16_000)) }
        let note = try VoiceCoding.encode(tone)
        let louder = patched(note, page: 0) { bytes, at in
            let head = at + 27 + Int(bytes[at + 26])
            let gain = Int16(6.0206 * 256)
            bytes[head + 16] = UInt8(UInt16(bitPattern: gain) & 0xFF)
            bytes[head + 17] = UInt8(UInt16(bitPattern: gain) >> 8)
        }
        func rms(_ data: Data) throws -> Double {
            let decoded = try VoiceCoding.decode(data)
            let samples = UnsafeBufferPointer(start: decoded.floatChannelData![0], count: Int(decoded.frameLength))
            let middle = samples[4_000..<12_000]
            return sqrt(middle.reduce(0) { $0 + Double($1 * $1) } / Double(middle.count))
        }
        XCTAssertEqual(try rms(louder) / rms(note), 2, accuracy: 0.05, "OpusHead's gain is not applied")
    }

    // MARK: R8 — packets of any duration

    /// R8. Notes made by another encoder (libopus) with 10, 20, 40 and 60 ms
    /// packets decode whole: one second (16,000 samples at 16 kHz) of 440 Hz.
    func testOtherEncodersPacketDurationsDecodeWhole() throws {
        for milliseconds in [10, 20, 40, 60] {
            let note = OpusFixtures.note(milliseconds)
            let reader = try OggOpusReader(note)
            XCTAssertEqual(reader.duration, 1, accuracy: 0.000_1, "\(milliseconds) ms: the length")
            XCTAssertEqual(reader.packetSamples48k.reduce(0, +) >= 48_312, true, "\(milliseconds) ms: the packets' durations")
            let decoded = try VoiceCoding.decode(note)
            XCTAssertEqual(decoded.frameLength, 16_000, "\(milliseconds) ms packets: the decoded note is not whole")
            let samples = UnsafeBufferPointer(start: decoded.floatChannelData![0], count: Int(decoded.frameLength))
            let middle = samples[2_000..<14_000]
            let crossings = zip(middle, middle.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
            XCTAssertEqual(Double(crossings) / 0.75, 440, accuracy: 10, "\(milliseconds) ms: not the 440 Hz tone")
        }
    }

    // MARK: R5 — a location in any image of a file

    private func multiImage(_ type: UTType, frames: Int, located: Bool) -> Data {
        let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 0.8, green: 0.3, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let image = context.makeImage()!
        let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 45.46, kCGImagePropertyGPSLatitudeRef: "N",
                                    kCGImagePropertyGPSLongitude: 9.19, kCGImagePropertyGPSLongitudeRef: "E"]
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, frames, nil)!
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for index in 0..<frames {
            var properties: [CFString: Any] = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.3]]
            // The location on the last image only (a page other than the first).
            if located, index == frames - 1 { properties[kCGImagePropertyGPSDictionary] = gps }
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func anyLocation(_ data: Data) -> Bool {
        let source = CGImageSourceCreateWithData(data as CFData, nil)!
        return (0..<CGImageSourceGetCount(source)).contains {
            (CGImageSourceCopyPropertiesAtIndex(source, $0, nil) as? [CFString: Any])?[kCGImagePropertyGPSDictionary] != nil
        }
    }

    /// R5a. A multi-page TIFF with a location on its second page goes with
    /// both pages and no location; its original is kept for Full quality.
    /// One with no location goes as it is.
    func testLocatedMultiPageFileIsRewrittenWithoutLocation() throws {
        let located = multiImage(.tiff, frames: 2, located: true)
        XCTAssertTrue(anyLocation(located), "precondition: the TIFF carries a location")
        let file = try photo(located, name: "scan.tiff", type: .tiff)
        XCTAssertNotEqual(file.data, located, "a located multi-page file went as it is")
        XCTAssertFalse(anyLocation(file.data), "the default copy carries a location")
        XCTAssertEqual(CGImageSourceGetCount(CGImageSourceCreateWithData(file.data as CFData, nil)!), 2, "a page was lost")
        XCTAssertEqual(file.fullQuality, .original(located, name: "scan.tiff", mime: "image/tiff", dimensions: "64x48"))
        let plain = multiImage(.tiff, frames: 2, located: false)
        XCTAssertEqual(try photo(plain, name: "scan.tiff", type: .tiff).data, plain)
    }

    /// R5d. A located two-page TIFF whose pages are turned (EXIF orientation
    /// 6) is rewritten upright: each page 48×64 (it was 64×48 turned), with
    /// no orientation tag left to say otherwise. (Codex round 2's note.)
    func testRewrittenPagesKeepTheirOrientation() throws {
        let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 45.46, kCGImagePropertyGPSLatitudeRef: "N",
                                    kCGImagePropertyGPSLongitude: 9.19, kCGImagePropertyGPSLongitudeRef: "E"]
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, UTType.tiff.identifier as CFString, 2, nil)!
        for _ in 0..<2 {
            CGImageDestinationAddImage(destination, context.makeImage()!,
                                       [kCGImagePropertyOrientation: 6, kCGImagePropertyGPSDictionary: gps] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let file = try photo(output as Data, name: "scan.tiff", type: .tiff)
        let source = CGImageSourceCreateWithData(file.data as CFData, nil)!
        XCTAssertEqual(CGImageSourceGetCount(source), 2)
        for index in 0..<2 {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
            XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 48, "page \(index) is not upright")
            XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 64, "page \(index) is not upright")
            XCTAssertEqual((properties[kCGImagePropertyOrientation] as? Int) ?? 1, 1, "page \(index) still says it is turned")
            XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
        }
    }

    /// R5e. (Build 3, Codex round 3's note on R5d: uniform pixels prove the
    /// size, not the direction.) A located two-page TIFF whose pages carry a
    /// red corner (stored top left, the rest blue): page 0 turned (EXIF 6:
    /// shown turned a quarter clockwise), page 1 mirrored (EXIF 2). Each is
    /// rewritten as shown: the red corner is top right on both, the top left
    /// is blue; no orientation tag, no location.
    func testRewrittenPagesKeepTheirDirectionAndMirroring() throws {
        let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        // Quartz draws from the bottom: the stored top rows are y 36…48.
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 36, width: 16, height: 12))
        let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 45.46, kCGImagePropertyGPSLatitudeRef: "N",
                                    kCGImagePropertyGPSLongitude: 9.19, kCGImagePropertyGPSLongitudeRef: "E"]
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, UTType.tiff.identifier as CFString, 2, nil)!
        for orientation in [6, 2] {
            CGImageDestinationAddImage(destination, context.makeImage()!,
                                       [kCGImagePropertyOrientation: orientation, kCGImagePropertyGPSDictionary: gps] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let file = try photo(output as Data, name: "scan.tiff", type: .tiff)
        let source = CGImageSourceCreateWithData(file.data as CFData, nil)!
        XCTAssertEqual(CGImageSourceGetCount(source), 2)
        // (shown width, height; a point inside the red corner as shown; the top left)
        let expected: [(Int, Int, (Int, Int), (Int, Int))] = [(48, 64, (42, 8), (4, 4)), (64, 48, (56, 6), (4, 4))]
        for (index, (width, height, red, topLeft)) in expected.enumerated() {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
            XCTAssertEqual((properties[kCGImagePropertyOrientation] as? Int) ?? 1, 1, "page \(index) still carries a direction")
            XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, index, nil))
            XCTAssertEqual(image.width, width, "page \(index)")
            XCTAssertEqual(image.height, height, "page \(index)")
            let at = pixels(of: image)
            let corner = at(red.0, red.1), left = at(topLeft.0, topLeft.1)
            XCTAssertTrue(corner.r > 150 && corner.b < 100, "page \(index): the red corner is not top right (\(corner))")
            XCTAssertTrue(left.b > 150 && left.r < 100, "page \(index): the top left is not blue (\(left))")
        }
    }

    /// Reads `image` as RGBA, rows from the top: the colour at (x, y).
    private func pixels(of image: CGImage) -> (Int, Int) -> (r: Int, g: Int, b: Int) {
        let width = image.width, height = image.height
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        buffer.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return { x, y in
            let i = (y * width + x) * 4
            return (Int(buffer[i]), Int(buffer[i + 1]), Int(buffer[i + 2]))
        }
    }

    /// R5b. An animation rewritten without its metadata keeps its frames and
    /// their timing (`sanitize`, which a located animation goes through: R5a
    /// shows the routing with a TIFF, since iOS writes no location into a GIF;
    /// macOS does, and the probe there kept the frames without it).
    func testSanitizedAnimationKeepsItsFramesAndTiming() throws {
        let gif = multiImage(.gif, frames: 3, located: false)
        let clean = try XCTUnwrap(PhotoCompression.sanitize(CGImageSourceCreateWithData(gif as CFData, nil)!, type: .gif))
        let source = CGImageSourceCreateWithData(clean as CFData, nil)!
        XCTAssertEqual(CGImageSourceGetCount(source), 3, "the animation lost frames")
        let delay = ((CGImageSourceCopyPropertiesAtIndex(source, 1, nil) as? [CFString: Any])?[kCGImagePropertyGIFDictionary]
                     as? [CFString: Any])?[kCGImagePropertyGIFDelayTime] as? Double
        XCTAssertEqual(try XCTUnwrap(delay), 0.3, accuracy: 0.01, "the animation lost its timing")
        XCTAssertFalse(anyLocation(clean))
    }

    /// R5c. A located photo whose compressed copy cannot be made is refused,
    /// never sent as it is; one with no location goes as it is (as before).
    func testLocatedPhotoThatCannotBeCompressedIsRefused() {
        MediaPolicy.compressionFailsForTesting = true
        let located = picture(width: 2400, height: 1800, located: true)
        XCTAssertEqual(PhotoCompression.prepare(located, name: "a.jpg", type: .jpeg).failure, .unreadable,
                       "a located photo went as it is when its copy could not be made")
        let plain = picture(width: 2400, height: 1800)
        if case .success(let file) = PhotoCompression.prepare(plain, name: "b.jpg", type: .jpeg) {
            XCTAssertEqual(file.data, plain)
        } else {
            XCTFail("a photo with no location was refused")
        }
    }

    // MARK: R6 — a video compression always ends

    private func audioVideo(seconds: Double) async throws -> URL {
        let video = try await movie(seconds: seconds, width: 640, height: 360, bitRate: 4_000_000, grain: true, portrait: false, located: false)
        defer { try? FileManager.default.removeItem(at: video) }
        return try await movieWithAudio(seconds: seconds, video: video)
    }

    private func compress(_ source: URL, cancelAfter: Double? = nil) async throws -> (Result<PickedFile, MediaRefusal>, Double) {
        let copy = try scratchCopy(source)
        let start = Date()
        let task = Task { await VideoCompression.prepare(movie: copy, name: "clip.mov", type: .quickTimeMovie) { _ in } }
        if let cancelAfter {
            try await Task.sleep(nanoseconds: UInt64(cancelAfter * 1_000_000_000))
            task.cancel()
        }
        let result = await task.value
        return (result, Date().timeIntervalSince(start))
    }

    /// R6a. A track that stops being fed (its input never asks again), then
    /// a cancellation: the job ends at once as cancelled, with nothing left,
    /// for the video track and for the audio track.
    func testStalledTrackThenCancelEndsAtOnce() async throws {
        MediaScratch.sweep()
        let source = try await audioVideo(seconds: 4)
        defer { try? FileManager.default.removeItem(at: source) }
        let audioTracks = try await AVURLAsset(url: source).loadTracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 1, "precondition: an audio track")
        for video in [true, false] {
            VideoCompression.faultsForTesting = .init(stall: (video: video, afterSamples: 3))
            let (result, seconds) = try await compress(source, cancelAfter: 1)
            XCTAssertEqual(result.failure, .cancelled, "\(video ? "video" : "audio") stalled: \(result)")
            XCTAssertLessThan(seconds, 5, "\(video ? "video" : "audio") stalled: the cancellation waited")
            XCTAssertEqual(MediaScratch.leftovers(), [], "\(video ? "video" : "audio") stalled: files were left")
        }
    }

    /// R6b. An append that fails on one track ends the whole job (the other
    /// track does not keep it waiting), with nothing left.
    func testFailedAppendEndsTheJob() async throws {
        MediaScratch.sweep()
        let source = try await audioVideo(seconds: 4)
        defer { try? FileManager.default.removeItem(at: source) }
        for video in [true, false] {
            VideoCompression.faultsForTesting = .init(failAppend: (video: video, afterSamples: 3))
            let (result, seconds) = try await compress(source)
            XCTAssertEqual(result.failure, .unreadable, "\(video ? "video" : "audio") append failed: \(result)")
            XCTAssertLessThan(seconds, 20, "\(video ? "video" : "audio") append failed: the job waited")
            XCTAssertEqual(MediaScratch.leftovers(), [])
        }
    }

    /// R6c. A track that stops with no cancellation and no error: the
    /// watchdog ends the job as failed once nothing has moved for its limit.
    func testStallEndsByTheWatchdog() async throws {
        MediaScratch.sweep()
        let source = try await audioVideo(seconds: 4)
        defer { try? FileManager.default.removeItem(at: source) }
        VideoCompression.faultsForTesting = .init(stall: (video: true, afterSamples: 3), stallSeconds: 1)
        let (result, seconds) = try await compress(source)
        XCTAssertEqual(result.failure, .unreadable, "\(result)")
        XCTAssertLessThan(seconds, 15, "the stalled job was not ended")
        XCTAssertEqual(MediaScratch.leftovers(), [])
    }

    /// R6d. A cancellation while the file is being finished: the
    /// compression itself says cancelled (its caller then deletes the
    /// output), it does not report a finished file.
    func testCancelWhileFinishing() async throws {
        MediaScratch.sweep()
        let source = try await audioVideo(seconds: 2)
        defer { try? FileManager.default.removeItem(at: source) }
        let gate = Gate()
        let reached = Gate()
        VideoCompression.faultsForTesting = .init(beforeFinish: {
            await reached.open()
            await gate.wait()
        })
        let output = try MediaScratch.newFile("mp4")
        defer { try? FileManager.default.removeItem(at: output) }
        let task = Task { await VideoCompression.transcode(source, to: output) { _ in } }
        await reached.wait()
        task.cancel()
        await gate.open()
        let result = await task.value
        switch result {
        case .failure(let refusal): XCTAssertEqual(refusal, .cancelled)
        case .success: XCTFail("a cancellation while finishing reported a finished file")
        }
    }

    /// R6e. A cancellation while the writer's "finished" is held (the hold
    /// runs in the writer's own completion, after AVFoundation has finished
    /// the file): the compression ends at once as cancelled, without waiting
    /// for that completion; the job's folder goes; the late "finished"
    /// changes nothing. (Codex round 2: the wait for the finish was outside
    /// every cancellation.) (Codex round 3) it does not show the folder
    /// removed while AVFoundation is still writing: the hold comes after.
    func testCancelWhileTheWriterFinishes() async throws {
        MediaScratch.sweep()
        let source = try await audioVideo(seconds: 2)
        defer { try? FileManager.default.removeItem(at: source) }
        let gate = Gate()
        let reached = Gate()
        VideoCompression.faultsForTesting = .init(holdFinish: {
            await reached.open()
            await gate.wait()
        })
        // Opened anyway after 10 s, so that a planted bug cannot hang the run.
        Task { try? await Task.sleep(nanoseconds: 10_000_000_000); await gate.open() }
        let copy = try scratchCopy(source)
        let task = Task { await VideoCompression.prepare(movie: copy, name: "clip.mov", type: .quickTimeMovie) { _ in } }
        await reached.wait()
        let start = Date()
        task.cancel()
        let result = await task.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 2, "the cancellation waited for the writer to finish")
        XCTAssertEqual(result.failure, .cancelled, "\(result)")
        XCTAssertEqual(MediaScratch.leftovers(), [], "the job's folder was left")
        await gate.open()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(MediaScratch.leftovers(), [], "the writer's late finish left a file")
    }

    // MARK: R7 — an activation is not a return

    /// R7. The outage shown, then the app made active again without having
    /// been behind (Control Center): still "Computer offline", no new grace,
    /// however often.
    func testReactivationDoesNotRearmTheGrace() {
        var grace = ConnectionGrace()
        grace.launched(now: at(0))
        XCTAssertTrue(isOfflineState(shown(grace, online: false, 11)), "precondition: the outage is shown")
        for second in [12.0, 13, 14] {
            grace.foreground(now: at(second))
            XCTAssertTrue(isOfflineState(shown(grace, online: false, second + 0.5)),
                          "an activation without going behind hid the outage again")
        }
        // A real return from behind, after the outage was shown, begins none either.
        grace.background(online: false, now: at(20))
        grace.foreground(now: at(30))
        XCTAssertTrue(isOfflineState(shown(grace, online: false, 30.5)))
    }
}

private extension Result where Failure == MediaRefusal {
    var failure: MediaRefusal? {
        if case .failure(let refusal) = self { return refusal }
        return nil
    }
}
