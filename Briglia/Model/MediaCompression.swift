import AVFoundation
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

// (Media slice, the owner's decisions of 2026-11-29) photos and videos are
// compressed by default, like WhatsApp; "Full quality" (off by default, per
// message) sends the original instead. Everything here runs on the phone
// before the file reaches the link: the link sends whichever copy the
// message's switch chooses (`OutgoingFile.resolved`).

/// The rules, in one place (the tests read them).
enum MediaPolicy {
    /// A photo's long side after compression, in pixels (never enlarged).
    static let photoLongSide = 1600
    /// The JPEG quality of a compressed photo.
    static let photoQuality: CGFloat = 0.75
    /// "Already small": a photo with a long side of at most `photoLongSide`
    /// and at most this many bytes is sent as it is (unless it carries a
    /// location: then it is re-encoded, so that the default never sends one).
    static let smallPhotoBytes = 1_000_000
    /// The video's frame: 720p (1280×720 landscape, 720×1280 portrait; the
    /// short side at most 720, the long side at most 1280, never enlarged).
    static let videoLongSide = 1280
    static let videoShortSide = 720
    /// The compressed video's bit rates: H.264 at 2.5 Mbit/s and AAC at
    /// 128 kbit/s, about 20 MB a minute, so a video of about two and a half
    /// minutes fits in 50 MB. (Apple's 1280×720 preset chose about
    /// 7.4 Mbit/s on the test clip: 56 MB for one minute, over the limit.)
    static let videoBitRate = 2_500_000
    static let audioBitRate = 128_000
    /// The largest file the computer takes (S10).
    static var maximumBytes: Int {
        #if DEBUG
        if let limitForTesting { return limitForTesting }
        #endif
        return PickedFile.maximumBytes
    }
    #if DEBUG
    /// Test only (the unit tests): a smaller limit, so that "over 50 MB" can
    /// be checked without 50 MB files. Nothing in the app sets it.
    nonisolated(unsafe) static var limitForTesting: Int?
    /// Test only (the unit tests): the compressed copy cannot be made, as
    /// for an image whose properties read but whose pixels do not decode
    /// (ImageIO makes a thumbnail even of a truncated JPEG, so no such file
    /// is at hand). Nothing in the app sets it.
    nonisolated(unsafe) static var compressionFailsForTesting = false
    #endif
}

// MARK: - The scratch folder

/// Where a video is copied and compressed: a folder of the app's temporary
/// directory that holds only this work. Every file in it is deleted when its
/// job ends (done, refused, cancelled), and the whole folder at every launch
/// (a job a crash interrupted), before any job can begin.
enum MediaScratch {
    static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("briglia-media", isDirectory: true)
    }

    /// A new, unused path in the folder (the folder is made when missing).
    static func newFile(_ extension: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(`extension`)
    }

    /// (Found by MV1) a folder of its own for one compression: AVAssetWriter
    /// leaves a work folder beside its output (`<name>.sb-…`), so the whole
    /// folder goes when the job ends.
    static func newJobFolder() throws -> URL {
        let folder = directory.appendingPathComponent("job-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// At launch: what an interrupted job left.
    static func sweep() {
        try? FileManager.default.removeItem(at: directory)
    }

    /// The files in the folder now (the tests count them).
    static func leftovers() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    }
}

/// Why a photo or a video could not be prepared.
enum MediaRefusal: Error, Equatable {
    /// Not readable as an image or a video.
    case unreadable
    /// Over 50 MB even compressed (or, for what is not compressed, as it is).
    case tooLarge
    /// The user cancelled it.
    case cancelled
}

// MARK: - Photos

enum PhotoCompression {
    /// A photo of the library or the camera, as the composer gets it: the
    /// default copy and, when it differs, the original for "Full quality".
    ///
    /// - An animated image (a GIF, or any image of more than one frame) is
    ///   sent as it is: compressing it would keep one frame.
    /// - A small photo (`MediaPolicy.smallPhotoBytes`, `photoLongSide`) with
    ///   no location is sent as it is.
    /// - Otherwise the compressed copy: the long side at most 1600 px, the
    ///   orientation applied, JPEG at 0.75 (PNG when the image has
    ///   transparency), no metadata at all (no location, no camera details).
    ///   When that copy is not smaller and the original has no location, the
    ///   original goes instead.
    /// - Over 50 MB: a single copy is refused; an original over 50 MB with
    ///   a compressed copy keeps the copy (`FullQualityCopy.tooLarge`).
    static func prepare(_ data: Data, name: String, type: UTType?) -> Result<PickedFile, MediaRefusal> {
        let originalName = name
        let originalMime = type?.preferredMIMEType ?? "image/jpeg"
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            return .failure(.unreadable)
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? UInt32).flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        let turned = [.left, .right, .leftMirrored, .rightMirrored].contains(orientation)
        let shown = turned ? "\(height)x\(width)" : "\(width)x\(height)"
        let sourceType = (CGImageSourceGetType(source) as String?).flatMap(UTType.init) ?? type
        let original = PickedFile(data: data, name: originalName, mime: sourceType?.preferredMIMEType ?? originalMime,
                                  kind: .photo, dimensions: shown)
        // (Codex round 1, R5) a location in any of the file's images counts:
        // the default copy never carries one, whatever the file.
        let count = CGImageSourceGetCount(source)
        let located = (0..<count).contains { index in
            (CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])?[kCGImagePropertyGPSDictionary] != nil
        }
        // An animation (a GIF, or any file of more than one image: an APNG,
        // a HEIC sequence, a multi-page TIFF) goes with all its images: as it
        // is when it carries no location; rewritten image by image with no
        // metadata but its timing when it does (refused if that fails).
        if count > 1 || sourceType?.conforms(to: .gif) == true {
            guard located else {
                return data.count <= MediaPolicy.maximumBytes ? .success(original) : .failure(.tooLarge)
            }
            guard let type = sourceType, let clean = sanitize(source, type: type),
                  clean.count <= MediaPolicy.maximumBytes else { return .failure(.unreadable) }
            var file = PickedFile(data: clean, name: originalName, mime: original.mime, kind: .photo, dimensions: shown)
            file.fullQuality = data.count <= MediaPolicy.maximumBytes
                ? .original(data, name: original.name, mime: original.mime, dimensions: shown)
                : .tooLarge(data.count)
            return .success(file)
        }
        let longSide = max(width, height)
        if !located, longSide <= MediaPolicy.photoLongSide, data.count <= MediaPolicy.smallPhotoBytes {
            return .success(original)
        }
        let alpha = properties[kCGImagePropertyHasAlpha] as? Bool == true
        guard let compressed = compress(source, longSide: min(longSide, MediaPolicy.photoLongSide), alpha: alpha) else {
            // Not decodable as pixels: the original as it is, when it fits and
            // carries no location; a located one is refused, never sent with
            // its location (Codex round 1, R5).
            if located { return .failure(.unreadable) }
            return data.count <= MediaPolicy.maximumBytes ? .success(original) : .failure(.tooLarge)
        }
        if !located, compressed.data.count >= data.count {
            return data.count <= MediaPolicy.maximumBytes ? .success(original) : .failure(.tooLarge)
        }
        let base = (originalName as NSString).deletingPathExtension
        var file = PickedFile(data: compressed.data, name: (base.isEmpty ? "photo" : base) + (alpha ? ".png" : ".jpg"),
                              mime: alpha ? "image/png" : "image/jpeg", kind: .photo, dimensions: compressed.dimensions)
        guard file.data.count <= MediaPolicy.maximumBytes else { return .failure(.tooLarge) }
        file.fullQuality = data.count <= MediaPolicy.maximumBytes
            ? .original(data, name: original.name, mime: original.mime, dimensions: shown)
            : .tooLarge(data.count)
        return .success(file)
    }

    /// A photo just taken with the camera: its full-resolution JPEG (0.85,
    /// as before this slice) is the original, then the same rule.
    static func prepare(_ image: UIImage) -> Result<PickedFile, MediaRefusal> {
        guard let data = image.jpegData(compressionQuality: 0.85) else { return .failure(.unreadable) }
        return prepare(data, name: "photo.jpg", type: .jpeg)
    }

    /// The compressed copy: ImageIO's thumbnail with the orientation applied
    /// (the transform), encoded afresh with no properties but the quality,
    /// so no metadata of the original goes with it.
    static func compress(_ source: CGImageSource, longSide: Int, alpha: Bool) -> (data: Data, dimensions: String)? {
        #if DEBUG
        if MediaPolicy.compressionFailsForTesting { return nil }
        #endif
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        let type = (alpha ? UTType.png : UTType.jpeg).identifier as CFString
        guard let destination = CGImageDestinationCreateWithData(output, type, 1, nil) else { return nil }
        let properties: [CFString: Any] = alpha ? [:] : [kCGImageDestinationLossyCompressionQuality: MediaPolicy.photoQuality]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (output as Data, "\(image.width)x\(image.height)")
    }
}

extension PhotoCompression {
    /// Every image of a file of several (an animation, pages), written again
    /// in its own type with nothing of the original's metadata but the
    /// timing that makes it an animation (each frame's delay, the loop
    /// count). Nil when it cannot be done.
    static func sanitize(_ source: CGImageSource, type: UTType) -> Data? {
        let count = CGImageSourceGetCount(source)
        let output = NSMutableData()
        guard count > 0, let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, count, nil) else { return nil }
        let fileProperties = CGImageSourceCopyProperties(source, nil) as? [CFString: Any] ?? [:]
        var whole: [CFString: Any] = [:]
        if let gif = fileProperties[kCGImagePropertyGIFDictionary] as? [CFString: Any], let loop = gif[kCGImagePropertyGIFLoopCount] {
            whole[kCGImagePropertyGIFDictionary] = [kCGImagePropertyGIFLoopCount: loop]
        }
        if let png = fileProperties[kCGImagePropertyPNGDictionary] as? [CFString: Any], let loop = png[kCGImagePropertyAPNGLoopCount] {
            whole[kCGImagePropertyPNGDictionary] = [kCGImagePropertyAPNGLoopCount: loop]
        }
        CGImageDestinationSetProperties(destination, whole as CFDictionary)
        for index in 0..<count {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
            // (Codex round 2) each image upright, at its full size: its
            // orientation applied to the pixels, since the tag that said it
            // is not written again.
            let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
            let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
            guard width > 0, height > 0, let image = CGImageSourceCreateThumbnailAtIndex(source, index, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            ] as CFDictionary) else { return nil }
            var frame: [CFString: Any] = [:]
            if let gif = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
                var timing: [CFString: Any] = [:]
                for key in [kCGImagePropertyGIFDelayTime, kCGImagePropertyGIFUnclampedDelayTime] { timing[key] = gif[key] }
                frame[kCGImagePropertyGIFDictionary] = timing
            }
            if let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any] {
                var timing: [CFString: Any] = [:]
                for key in [kCGImagePropertyAPNGDelayTime, kCGImagePropertyAPNGUnclampedDelayTime] { timing[key] = png[key] }
                frame[kCGImagePropertyPNGDictionary] = timing
            }
            CGImageDestinationAddImage(destination, image, frame as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

// MARK: - Videos

enum VideoCompression {
    /// A video of the library, already copied into `MediaScratch` (`movie`).
    /// Compresses it into the scratch folder, reads what is sent into
    /// memory, and deletes every file it made and `movie` itself, whatever
    /// happens (done, refused, cancelled, thrown).
    ///
    /// - The default copy: H.264 720p MP4 (`MediaPolicy`), the picture turned
    ///   upright (its rotation applied to the pixels), no metadata (no location).
    /// - The original goes with "Full quality" when it is at most 50 MB;
    ///   over 50 MB, "Full quality" offers the compressed copy instead.
    /// - When the compressed copy is not smaller and the original fits and
    ///   carries no location, the original is the only copy (a video
    ///   already small).
    /// - When the compressed copy is over 50 MB: refused.
    static func prepare(movie: URL, name: String, type: UTType?,
                        progress: @escaping @Sendable (Double) -> Void) async -> Result<PickedFile, MediaRefusal> {
        defer { try? FileManager.default.removeItem(at: movie) }
        let originalSize = ((try? movie.resourceValues(forKeys: [.fileSizeKey]))?.fileSize) ?? 0
        let job: URL
        do { job = try MediaScratch.newJobFolder() } catch { return .failure(.unreadable) }
        defer { try? FileManager.default.removeItem(at: job) }
        let output = job.appendingPathComponent("compressed.mp4")
        // (Build 3) the tray's thumbnail, first: shown while the video is
        // compressed (`MediaPosterSink`) and then with the ready file.
        // The phone's own: never sent (`OutgoingFile.resolved` drops it).
        let tray = await VideoPosterMaker.make(from: movie, longSide: VideoPosterPolicy.trayLongSide,
                                               timeLimit: VideoPosterPolicy.trayTimeLimit)?.jpeg
        if let tray { MediaPosterSink.current?(tray) }
        let located = await carriesLocation(movie)
        let exported = await transcode(movie, to: output, progress: progress)
        if Task.isCancelled { return .failure(.cancelled) }
        guard case .success(let frame) = exported else {
            if case .failure(let refusal) = exported { return .failure(refusal) }
            return .failure(.unreadable)
        }
        let compressedSize = ((try? output.resourceValues(forKeys: [.fileSizeKey]))?.fileSize) ?? 0
        let originalFits = originalSize > 0 && originalSize <= MediaPolicy.maximumBytes
        let base = (name as NSString).deletingPathExtension
        let originalMime = type?.preferredMIMEType ?? "video/quicktime"
        // (Found by the laboratory: a short clip's compressed copy was larger,
        // and the original went with its location.) As for photos, the
        // default copy never carries a location: a located original goes
        // compressed even when that is not smaller.
        if originalFits, compressedSize >= originalSize, !located {
            guard let data = try? Data(contentsOf: movie) else { return .failure(.unreadable) }
            var file = PickedFile(data: data, name: name, mime: originalMime, kind: .video)
            file.poster = tray
            return .success(file)
        }
        guard compressedSize > 0, compressedSize <= MediaPolicy.maximumBytes else { return .failure(.tooLarge) }
        guard let data = try? Data(contentsOf: output) else { return .failure(.unreadable) }
        var file = PickedFile(data: data, name: (base.isEmpty ? "video" : base) + ".mp4", mime: "video/mp4", kind: .video,
                              dimensions: frame)
        if originalFits {
            guard let original = try? Data(contentsOf: movie) else { return .failure(.unreadable) }
            file.fullQuality = .original(original, name: name, mime: originalMime, dimensions: nil)
        } else {
            file.fullQuality = .tooLarge(originalSize)
        }
        file.poster = tray
        if Task.isCancelled { return .failure(.cancelled) }
        return .success(file)
    }

    /// Whether the video's metadata carries a location, in any form: every
    /// form AVFoundation reads (QuickTime's ISO 6709 keys, its user data,
    /// an MP4's 3GPP `loci`) has the common key "location". (Found by the
    /// planted bug W18: an MP4 keeps a location as `uiso/loci`, which the
    /// first list of identifiers missed.)
    static func carriesLocation(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        var items = (try? await asset.load(.metadata)) ?? []
        items += (try? await asset.load(.commonMetadata)) ?? []
        return items.contains { $0.commonKey == .commonKeyLocation }
    }

    /// The frame of the compressed video for a picture of `natural` size (as
    /// shown, the rotation applied): the aspect kept, the long side at
    /// most 1280 and the short side at most 720, never enlarged, even sides.
    static func frame(for natural: CGSize) -> CGSize {
        let width = abs(natural.width), height = abs(natural.height)
        guard width > 0, height > 0 else { return .zero }
        let long = max(width, height), short = min(width, height)
        let scale = min(1, CGFloat(MediaPolicy.videoLongSide) / long, CGFloat(MediaPolicy.videoShortSide) / short)
        func even(_ value: CGFloat) -> CGFloat { max(2, (value * scale / 2).rounded() * 2) }
        return CGSize(width: even(width), height: even(height))
    }

    /// The H.264/AAC MP4 at `output`, through AVAssetReader and
    /// AVAssetWriter (Apple's 1280×720 export preset has no bit rate of its
    /// own choosing: `MediaPolicy.videoBitRate`). `progress` gets 0…1. A
    /// cancelled task returns `.cancelled` at once (the caller deletes
    /// `output`): before the file is finished, the reader and the writer are
    /// cancelled; while the writer finishes the file, only the wait for it
    /// ends (Codex round 3: AVFoundation may still be writing then, into the
    /// job's folder the caller removes; `cancelWriting` there could block).
    /// Success: the frame "WxH" as shown (the rotation applied).
    static func transcode(_ input: URL, to output: URL,
                          progress: @escaping @Sendable (Double) -> Void) async -> Result<String, MediaRefusal> {
        let asset = AVURLAsset(url: input, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let video = try? await asset.loadTracks(withMediaType: .video).first,
              let natural = try? await video.load(.naturalSize),
              let transform = try? await video.load(.preferredTransform),
              let timeRange = try? await video.load(.timeRange),
              let duration = try? await asset.load(.duration) else {
            return .failure(.unreadable)
        }
        let audio = try? await asset.loadTracks(withMediaType: .audio).first
        // The picture upright (the track's rotation applied), then scaled to
        // the 720p frame: one video composition does both, and converts the
        // colours to Rec. 709 (an iPhone's HDR video becomes SDR, as H.264
        // 8-bit carries it).
        // The rotated picture's box, moved to the origin (a track whose
        // transform rotates without the matching translation would otherwise
        // be drawn outside the frame: found with a clip whose rotation came
        // from its display matrix alone).
        let box = CGRect(origin: .zero, size: natural).applying(transform)
        let placed = transform.concatenating(CGAffineTransform(translationX: -box.minX, y: -box.minY))
        let upright = box.size
        let size = frame(for: upright)
        guard size != .zero, let reader = try? AVAssetReader(asset: asset),
              let writer = try? AVAssetWriter(outputURL: output, fileType: .mp4) else { return .failure(.unreadable) }
        writer.shouldOptimizeForNetworkUse = true
        // No metadata of the original (its location among them).
        writer.metadata = []

        let scale = size.width / max(1, upright.width)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: video)
        layer.setTransform(placed.concatenating(CGAffineTransform(scaleX: scale, y: scale)), at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: max(duration, timeRange.end))
        instruction.layerInstructions = [layer]
        let composition = AVMutableVideoComposition()
        composition.instructions = [instruction]
        composition.renderSize = size
        let rate = (try? await video.load(.nominalFrameRate)) ?? 30
        composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, min(60, rate.isFinite && rate > 0 ? rate.rounded() : 30))))
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        let videoOut = AVAssetReaderVideoCompositionOutput(videoTracks: [video], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        videoOut.videoComposition = composition
        videoOut.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOut) else { return .failure(.unreadable) }
        reader.add(videoOut)
        let videoIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: MediaPolicy.videoBitRate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
            ],
        ])
        videoIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoIn) else { return .failure(.unreadable) }
        writer.add(videoIn)

        var audioOut: AVAssetReaderTrackOutput?
        var audioIn: AVAssetWriterInput?
        if let audio {
            let out = AVAssetReaderTrackOutput(track: audio, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            let described = (try? await audio.load(.formatDescriptions))?.first
                .flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
            let channels = min(2, max(1, Int(described?.mChannelsPerFrame ?? 2)))
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: channels,
                AVSampleRateKey: 44_100,
                AVEncoderBitRateKey: MediaPolicy.audioBitRate,
            ])
            input.expectsMediaDataInRealTime = false
            if reader.canAdd(out), writer.canAdd(input) {
                reader.add(out)
                writer.add(input)
                audioOut = out
                audioIn = input
            }
        }

        guard reader.startReading(), writer.startWriting() else {
            reader.cancelReading()
            writer.cancelWriting()
            return .failure(.unreadable)
        }
        writer.startSession(atSourceTime: .zero)

        let total = max(duration.seconds, 0.001)
        let pairs: [(AVAssetReaderOutput, AVAssetWriterInput, Bool)] =
            [(videoOut, videoIn, true)] + (audioOut.flatMap { out in audioIn.map { (out, $0, false) } }.map { [$0] } ?? [])
        // (Codex round 1, R6) the job ends exactly once, whoever ends it: every
        // track done (success), a failed append, the reader or the writer
        // failing or no sample moving for `stallSeconds` (the watchdog), or a
        // cancellation. None of these waits for a track's next readiness.
        let settle = Settle(tracks: pairs.count)
        let queues = pairs.map { DispatchQueue(label: "com.permaevidence.briglia.media.\($0.2 ? "video" : "audio")") }
        var stallSeconds = 30.0
        #if DEBUG
        let faults = faultsForTesting
        if let seconds = faults?.stallSeconds { stallSeconds = seconds }
        #endif
        let finished: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                settle.install(done)
                for (index, (out, input, isVideo)) in pairs.enumerated() {
                    var appended = 0
                    input.requestMediaDataWhenReady(on: queues[index]) {
                        while input.isReadyForMoreMediaData {
                            if settle.isSettled { return }
                            #if DEBUG
                            if let stall = faults?.stall, stall.video == isVideo, appended >= stall.afterSamples { return }
                            #endif
                            guard let sample = out.copyNextSampleBuffer() else {
                                input.markAsFinished()
                                settle.trackDone()
                                return
                            }
                            if isVideo {
                                let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                                if time.isFinite { progress(min(0.99, max(0, time / total))) }
                            }
                            var accepted = input.append(sample)
                            #if DEBUG
                            if let failing = faults?.failAppend, failing.video == isVideo, appended >= failing.afterSamples { accepted = false }
                            #endif
                            guard accepted else { settle.end(false); return }
                            appended += 1
                            settle.moved()
                        }
                    }
                }
                // The watchdog: a reader or writer that failed, or a job where
                // nothing moved for `stallSeconds`, ends it as failed.
                let watchdog = DispatchSource.makeTimerSource(queue: .global())
                watchdog.schedule(deadline: .now() + 0.25, repeating: 0.25)
                watchdog.setEventHandler {
                    if writer.status == .failed || writer.status == .cancelled || reader.status == .failed
                        || settle.idleSeconds > stallSeconds {
                        settle.end(false)
                    }
                }
                settle.onEnd { watchdog.cancel() }
                watchdog.resume()
            }
        } onCancel: {
            settle.cancel()
        }
        // Whatever ended it, no track is in the middle of an append from here
        // (each queue drained; their next turn sees the job settled).
        for queue in queues { queue.sync {} }
        if !finished || Task.isCancelled || reader.status == .failed {
            reader.cancelReading()
            writer.cancelWriting()
            return .failure(Task.isCancelled || settle.wasCancelled ? .cancelled : .unreadable)
        }
        #if DEBUG
        if let beforeFinish = faults?.beforeFinish { await beforeFinish() }
        #endif
        // A cancellation before the file is finished is a cancellation.
        if Task.isCancelled { writer.cancelWriting(); return .failure(.cancelled) }
        // (Codex round 2) finishing the file ends exactly once too: when the
        // writer is done, or at once when the task is cancelled meanwhile (the
        // caller then deletes the job's folder; a finish that completes later
        // changes nothing). The cancellation ends the wait only: it does not
        // stop the writer, which may still write into the removed folder
        // until it is done (Codex round 3).
        let finishing = Settle(tracks: 1)
        let completed: Bool = await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
                finishing.install(done)
                writer.finishWriting {
                    #if DEBUG
                    if let holdFinish = faults?.holdFinish {
                        Task { await holdFinish(); finishing.end(writer.status == .completed) }
                        return
                    }
                    #endif
                    finishing.end(writer.status == .completed)
                }
            }
        } onCancel: {
            finishing.cancel()
        }
        if finishing.wasCancelled || Task.isCancelled { return .failure(.cancelled) }
        guard completed, writer.status == .completed else { return .failure(.unreadable) }
        progress(1)
        return .success("\(Int(size.width))x\(Int(size.height))")
    }

    #if DEBUG
    /// Test only (the unit tests): faults planted in the next compressions
    /// (a track that stops being fed, an append that fails, a shorter stall
    /// limit, a pause before the file is finished). Nothing in the app sets it.
    struct FaultsForTesting: @unchecked Sendable {
        var stall: (video: Bool, afterSamples: Int)?
        var failAppend: (video: Bool, afterSamples: Int)?
        var stallSeconds: Double?
        var beforeFinish: (@Sendable () async -> Void)?
        /// Holds the writer's "finished" until it returns (a finish that
        /// takes long: a cancellation meanwhile must not wait for it).
        var holdFinish: (@Sendable () async -> Void)?
    }
    nonisolated(unsafe) static var faultsForTesting: FaultsForTesting?
    #endif

    /// How a compression ends: exactly once (the continuation resumed once),
    /// with the time of the last sample that moved (the watchdog's stall).
    private final class Settle: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Bool, Never>?
        private var settled = false
        private var result: Bool?
        private var cancelled = false
        private var remaining: Int
        private var lastMove = DispatchTime.now().uptimeNanoseconds
        private var endings: [() -> Void] = []
        init(tracks: Int) { remaining = tracks }
        var isSettled: Bool { lock.withLock { settled } }
        var wasCancelled: Bool { lock.withLock { cancelled } }
        /// Seconds since a sample last moved, on the monotonic clock.
        var idleSeconds: Double { lock.withLock { Double(DispatchTime.now().uptimeNanoseconds &- lastMove) / 1_000_000_000 } }
        /// The continuation to resume; resumed at once if the job already ended.
        func install(_ continuation: CheckedContinuation<Bool, Never>) {
            let early: Bool? = lock.withLock {
                if settled { return result ?? false }
                self.continuation = continuation
                return nil
            }
            if let early { continuation.resume(returning: early) }
        }
        func moved() { lock.withLock { lastMove = DispatchTime.now().uptimeNanoseconds } }
        /// Work done once when the job ends (at once if it already has).
        func onEnd(_ work: @escaping () -> Void) {
            let now: Bool = lock.withLock {
                if settled { return true }
                endings.append(work)
                return false
            }
            if now { work() }
        }
        func trackDone() {
            let last = lock.withLock { () -> Bool in
                remaining -= 1
                return remaining == 0
            }
            if last { end(true) }
        }
        func cancel() {
            lock.withLock { cancelled = true }
            end(false)
        }
        func end(_ success: Bool) {
            let (resume, work, value): (CheckedContinuation<Bool, Never>?, [() -> Void], Bool) = lock.withLock {
                guard !settled else { return (nil, [], false) }
                settled = true
                let value = success && !cancelled
                result = value
                let pending = continuation
                continuation = nil
                let work = endings
                endings = []
                return (pending, work, value)
            }
            work.forEach { $0() }
            resume?.resume(returning: value)
        }
    }
}
