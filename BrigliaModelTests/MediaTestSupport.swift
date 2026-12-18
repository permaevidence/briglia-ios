import AVFoundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest

/// The media slice's tests share these: pictures and videos made here, and
/// the grace's clock. (A base class: the old-code run compiles it with the
/// tests marked OLD alone, against the shims below.)
class MediaTestCase: XCTestCase {
    override func tearDown() {
        MediaPolicy.limitForTesting = nil
        super.tearDown()
    }

    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
    /// "Connecting…" (said by name: the old code has no such state).
    func isConnecting(_ state: AssistantState) -> Bool { String(describing: state) == "connecting" }
    func isOfflineState(_ state: AssistantState) -> Bool { String(describing: state).hasPrefix("offline") }
    /// What the header shows for a not-online link with this grace.
    func shown(_ grace: ConnectionGrace, online: Bool, _ seconds: TimeInterval) -> AssistantState {
        RemoteMapping.assistantState(online: online, connecting: grace.connecting(online: online, now: at(seconds)),
                                     offlineSince: t0, status: nil, stateAt: nil)
    }
    /// A photo-like picture (a gradient with noise, so that it does not
    /// compress to nothing), encoded with the given properties.
    func picture(width: Int, height: Int, type: UTType = .jpeg, quality: Double = 0.9, orientation: Int? = nil,
                         located: Bool = false, alpha: Bool = false, noise: Bool = true, flat: Bool = false) -> Data {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: alpha ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue)!
        let buffer = context.data!.assumingMemoryBound(to: UInt8.self)
        var seed: UInt32 = 7
        for y in 0..<height {
            for x in 0..<width {
                seed = seed &* 1_664_525 &+ 1_013_904_223
                let n = noise ? Int(seed >> 26) : 0
                let i = (y * width + x) * 4
                buffer[i] = flat ? 200 : UInt8(clamping: x * 255 / width + n)
                buffer[i + 1] = flat ? 120 : UInt8(clamping: y * 255 / height + n)
                buffer[i + 2] = flat ? 40 : UInt8(clamping: (x + y) * 128 / (width + height) + n)
                buffer[i + 3] = alpha ? (x < width / 2 ? 0 : 255) : 255
            }
        }
        // A marker in the top-left corner (the first rows), to see where "up" went.
        let image = context.makeImage()!
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil)!
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if let orientation { properties[kCGImagePropertyOrientation] = orientation }
        properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFMake: "Apple", kCGImagePropertyTIFFModel: "iPhone 18 Pro"]
        if located {
            properties[kCGImagePropertyGPSDictionary] = [kCGImagePropertyGPSLatitude: 45.4642, kCGImagePropertyGPSLatitudeRef: "N",
                                                         kCGImagePropertyGPSLongitude: 9.19, kCGImagePropertyGPSLongitudeRef: "E"]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }
    func properties(_ data: Data) -> [CFString: Any] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return [:] }
        return properties
    }
    func photo(_ data: Data, name: String = "IMG_0001.jpg", type: UTType = .jpeg) throws -> PickedFile {
        switch PhotoCompression.prepare(data, name: name, type: type) {
        case .success(let file): return file
        // (Codex round 1) a refusal of a test photo is a failure, never a
        // skip that would remove the test's assertions.
        case .failure(let refusal):
            XCTFail("the photo was refused: \(refusal)")
            throw refusal
        }
    }
    /// A video made here: `seconds` of 1920×1080 at 30 fps (a moving
    /// gradient; `grain`: a little noise, like a camera's; `noisy`: nothing
    /// but noise, the costliest to compress), turned to portrait by its track's
    /// transform, with a location in its metadata, at `bitRate`.
    func movie(seconds: Double, width: Int = 1920, height: Int = 1080, bitRate: Int = 12_000_000, noisy: Bool = false, grain: Bool = false,
                       portrait: Bool = true, located: Bool = true, mp4: Bool = false) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("media-test-\(UUID().uuidString).\(mp4 ? "mp4" : "mov")")
        let writer = try AVAssetWriter(outputURL: url, fileType: mp4 ? .mp4 : .mov)
        let location = AVMutableMetadataItem()
        location.identifier = .quickTimeMetadataLocationISO6709
        location.value = "+45.4642+009.1900/" as NSString
        location.dataType = kCMMetadataBaseDataType_UTF8 as String
        // The same place in QuickTime's user data too (©xyz), a form an MP4
        // file keeps: the planted bug W18 (the original's metadata copied)
        // escaped while the test video carried only the first form, which
        // the MP4 writer drops on its own.
        let userData = AVMutableMetadataItem()
        userData.identifier = .quickTimeUserDataLocationISO6709
        userData.value = "+45.4642+009.1900/" as NSString
        userData.dataType = kCMMetadataBaseDataType_UTF8 as String
        writer.metadata = located ? [location, userData] : []
        // (`mp4`) an MP4 keeps its place only as 3GPP `loci` (`uiso/loci`),
        // which the writer makes of the common key.
        if mp4 {
            let common = AVMutableMetadataItem()
            common.identifier = .commonIdentifierLocation
            common.value = "+45.4642+009.1900/" as NSString
            common.dataType = kCMMetadataBaseDataType_UTF8 as String
            writer.metadata = located ? [common] : []
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitRate],
        ])
        if portrait { input.transform = CGAffineTransform(rotationAngle: .pi / 2).translatedBy(x: 0, y: -CGFloat(height)) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        // One long line of noise, copied into the rows at moving offsets
        // (costly to compress, cheap to make); without noise one gradient row.
        var seed: UInt32 = 11
        var line = [UInt8](repeating: 0, count: width * 4 + 65_536)
        for i in line.indices {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            line[i] = noisy ? UInt8(truncatingIfNeeded: seed >> 24)
                : UInt8(truncatingIfNeeded: (i / 4) / 8 + (grain ? Int(seed >> 28) : 0))
        }
        for frame in 0..<Int(seconds * 30) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let base = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(pixels)
            line.withUnsafeBufferPointer { source in
                for y in 0..<height {
                    let offset = noisy || grain ? (y * 97 + frame * 4_099) % 65_536 : (frame * 4) % 65_536
                    memcpy(base + y * row, source.baseAddress! + offset, width * 4)
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "the test's own video was not written: \(String(describing: writer.error))")
        return url
    }
    /// The test's movie as the library hands it: copied into the scratch folder.
    func scratchCopy(_ url: URL) throws -> URL {
        let copy = try MediaScratch.newFile(url.pathExtension)
        try FileManager.default.copyItem(at: url, to: copy)
        return copy
    }
    func size(_ url: URL) -> Int { ((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize) ?? 0 }
}

/// Progress values reported from the work's queues.
final class Progressions: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [Double] = []
    func add(_ value: Double) { lock.withLock { all.append(value) } }
    var values: [Double] { lock.withLock { all } }
}

/// (Media slice, voice notes) `seconds` of a speech-like sound written as a
/// WAV at `rate` (a microphone's 48 kHz by default): syllables about four a
/// second, a voice whose pitch wanders between 110 and 220 Hz with its
/// harmonics shaped like vowels, short pauses, a little breath noise.
func speechLike(seconds: Double, rate: Double = 48_000) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("speech-\(UUID().uuidString).wav")
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
    let frames = AVAudioFrameCount(seconds * rate)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    let out = buffer.floatChannelData![0]
    var phase = 0.0
    var seed: UInt32 = 5
    for i in 0..<Int(frames) {
        let t = Double(i) / rate
        let syllable = t * 4.1
        let envelope = max(0, sin(.pi * syllable.truncatingRemainder(dividingBy: 1))) * (Int(syllable) % 7 == 6 ? 0 : 1)
        let pitch = 165 + 55 * sin(2 * .pi * 0.37 * t) * sin(2 * .pi * 0.11 * t + 1)
        phase += 2 * .pi * pitch / rate
        let vowel = Int(syllable) % 3
        var sample = 0.0
        for harmonic in 1...20 {
            let frequency = pitch * Double(harmonic)
            let formant = [700.0, 1200, 300][vowel]
            let weight = exp(-pow((frequency - formant) / 500, 2)) + 0.3 * exp(-pow((frequency - 2400) / 600, 2)) + 0.05
            sample += weight * sin(phase * Double(harmonic)) / Double(harmonic)
        }
        seed = seed &* 1_664_525 &+ 1_013_904_223
        let noise = (Double(seed >> 8) / Double(1 << 24) - 0.5) * 0.04
        out[i] = Float(0.25 * envelope * sample + noise)
    }
    let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                                                          AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                                          AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false],
                               commonFormat: .pcmFormatFloat32, interleaved: false)
    try file.write(from: buffer)
    return url
}

/// (Codex round 1, R6) a movie with a video and an audio track: the test
/// movie (no location) and a tone written as AAC, joined into a .mov.
func movieWithAudio(seconds: Double, video: URL) async throws -> URL {
    let tone = FileManager.default.temporaryDirectory.appendingPathComponent("tone-\(UUID().uuidString).m4a")
    defer { try? FileManager.default.removeItem(at: tone) }
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)!
    let frames = AVAudioFrameCount(seconds * 44_100)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    for i in 0..<Int(frames) { buffer.floatChannelData![0][i] = Float(0.3 * sin(2 * .pi * 440 * Double(i) / 44_100)) }
    do {
        let file = try AVAudioFile(forWriting: tone, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100,
                                                               AVNumberOfChannelsKey: 1],
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }
    let composition = AVMutableComposition()
    let videoAsset = AVURLAsset(url: video)
    let audioAsset = AVURLAsset(url: tone)
    let videoTrack = try await videoAsset.loadTracks(withMediaType: .video).first!
    let audioTrack = try await audioAsset.loadTracks(withMediaType: .audio).first!
    let range = CMTimeRange(start: .zero, duration: CMTime(seconds: seconds, preferredTimescale: 600))
    try composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(range, of: videoTrack, at: .zero)
    try composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!.insertTimeRange(range, of: audioTrack, at: .zero)
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("media-av-\(UUID().uuidString).mov")
    let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)!
    export.outputURL = output
    export.outputFileType = .mov
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in export.exportAsynchronously { done.resume() } }
    guard export.status == .completed else { throw export.error ?? CocoaError(.fileWriteUnknown) }
    return output
}

/// A work that waits until the test opens it.
actor Gate {
    private var opened = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func open() {
        opened = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}


#if OLDCODE_MEDIA
// What `5c22847` did, for the old-code run (-D OLDCODE_MEDIA, with only the
// tests marked OLD): no grace ("Computer offline" at once), a library photo
// sent as its own bytes, a camera photo as its JPEG at 0.85, no video at all
// (the picker offered images only), no "Full quality".
struct ConnectionGrace: Equatable {
    static let seconds: TimeInterval = 10
    var until: Date? { nil }
    mutating func launched(now: Date) {}
    mutating func foreground(now: Date) {}
    mutating func background(online: Bool, now: Date) {}
    mutating func observe(online: Bool, now: Date) {}
    func connecting(online: Bool, now: Date) -> Bool { false }
    func refreshAt(online: Bool, now: Date) -> Date? { nil }
}
extension RemoteMapping {
    static func assistantState(online: Bool, connecting: Bool, offlineSince: Date, status: RemoteState.Status?, stateAt: Int64?) -> AssistantState {
        assistantState(online: online, offlineSince: offlineSince, status: status, stateAt: stateAt)
    }
}
enum MediaRefusal: Error, Equatable { case unreadable, tooLarge, cancelled }
enum FullQualityCopy: Equatable {
    case original(Data, name: String, mime: String, dimensions: String?)
    case tooLarge(Int)
}
extension PickedFile { var fullQuality: FullQualityCopy? { nil } }
enum MediaPolicy {
    static var limitForTesting: Int?
    static let smallPhotoBytes = 1_000_000
}
enum MediaScratch {
    static var directory: URL { FileManager.default.temporaryDirectory.appendingPathComponent("briglia-media", isDirectory: true) }
    static func newFile(_ ext: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
    }
    static func sweep() { try? FileManager.default.removeItem(at: directory) }
    static func leftovers() -> [URL] { (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] }
}
enum PhotoCompression {
    static func prepare(_ data: Data, name: String, type: UTType?) -> Result<PickedFile, MediaRefusal> {
        .success(PickedFile(data: data, name: name, mime: type?.preferredMIMEType ?? "image/jpeg", kind: .photo))
    }
    static func prepare(_ image: UIImage) -> Result<PickedFile, MediaRefusal> {
        guard let data = image.jpegData(compressionQuality: 0.85) else { return .failure(.unreadable) }
        return .success(PickedFile(data: data, name: "photo.jpg", mime: "image/jpeg", kind: .photo))
    }
}
enum VideoCompression {
    static func prepare(movie: URL, name: String, type: UTType?, progress: @escaping @Sendable (Double) -> Void) async -> Result<PickedFile, MediaRefusal> {
        try? FileManager.default.removeItem(at: movie)
        return .failure(.unreadable)
    }
}
// The old recorder (`VoiceRecorder`): AAC, 22.05 kHz, mono, quality medium,
// no bit rate set, in `voice.m4a` (`audio/mp4`); the same encoder through
// AVAudioFile.
enum VoiceCoding {
    static func note(encoding recording: URL) -> PickedFile? {
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("old-voice-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: target) }
        guard let input = try? AVAudioFile(forReading: recording),
              let source = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(input.length)),
              (try? input.read(into: source)) != nil,
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 22_050, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source.format, to: mono),
              let resampled = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(Double(source.frameLength) * 22_050 / source.format.sampleRate) + 1024)
        else { return nil }
        var fed = false
        var error: NSError?
        _ = converter.convert(to: resampled, error: &error) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true; status.pointee = .haveData; return source
        }
        do {
            let file = try AVAudioFile(forWriting: target, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 22_050, AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue,
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: resampled)
        } catch { return nil }
        guard let data = try? Data(contentsOf: target) else { return nil }
        return PickedFile(data: data, name: "voice.m4a", mime: "audio/mp4", kind: .voice)
    }
}
#endif
