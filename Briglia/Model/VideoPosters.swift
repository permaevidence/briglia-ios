import AVFoundation
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

// (Build 3) a video in
// the chat is shown like WhatsApp and Telegram show one: a still frame with a
// play button and its duration, sent and received alike; a tap still opens
// the full-screen player. Everything here is the phone's own: the poster is
// made on the phone from the file it keeps, nothing about it goes over the
// link (no BrigliaLink or wire change).

/// The rules, in one place (the tests read them).
enum VideoPosterPolicy {
    /// The poster's long side, in pixels (never enlarged).
    static let longSide = 640
    /// The composer tray's small thumbnail.
    static let trayLongSide = 160
    /// The JPEG quality of a poster.
    static let quality: CGFloat = 0.7
    /// The frame shown: at `frameSecond`, or the first frame of a clip
    /// shorter than `shortClip` (or of unknown length).
    static let frameSecond: Double = 1
    static let shortClip: Double = 2
    /// A file whose poster is not made in this time gets the plain row: a
    /// slow or broken file never holds the chat.
    static let timeLimit: TimeInterval = 10
    /// The tray's thumbnail waits less: compressing waits for it.
    static let trayTimeLimit: TimeInterval = 3

    /// The second of the frame a poster shows.
    static func frameTime(duration: Double?) -> Double {
        guard let duration, duration.isFinite, duration >= shortClip else { return 0 }
        return frameSecond
    }

    /// "0:07", "1:05", "1:02:03" (rounded to the second, as chat apps show it).
    static func durationText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        let hours = total / 3600, minutes = (total % 3600) / 60, rest = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
}

/// A video's poster: a small JPEG (no metadata) of the frame shown, the
/// frame's size as shown (its track's transform applied) and the duration.
struct VideoPoster: Equatable, Sendable, Codable {
    var jpeg: Data
    var width: Int
    var height: Int
    /// Nil when the file did not say.
    var seconds: Double?

    /// What is kept beside the JPEG (`VideoPosterStore`).
    struct Info: Codable, Equatable {
        var width: Int
        var height: Int
        var seconds: Double?
    }
}

enum VideoPosterMaker {
    #if DEBUG
    /// Test only (the unit tests): a stall before the frame is made (a slow
    /// file), and a call between making a poster and keeping it. Nothing in
    /// the app sets them.
    nonisolated(unsafe) static var posterStallForTesting: TimeInterval = 0
    nonisolated(unsafe) static var posterBeforeStoreForTesting: (() -> Void)?
    #endif

    /// The poster of the video at `url`, or nil (no video track, unreadable,
    /// or not made within `timeLimit`). Off the interface's thread.
    /// `mime`: the file's type, as its row says. A vault file has no
    /// extension (it is kept under the row's id), and without one AVFoundation
    /// cannot tell a video (found by VP-e: no kept video had a poster).
    static func make(from url: URL, mime: String? = nil, longSide: Int = VideoPosterPolicy.longSide,
                     timeLimit: TimeInterval = VideoPosterPolicy.timeLimit) async -> VideoPoster? {
        // The work runs on its own; this returns at the first of its result
        // and the time limit, without waiting for the other (a task group
        // would wait for its work even when cancelled, and AVFoundation may
        // not stop at once). Late work is cancelled and its result unused.
        let work = Task.detached(priority: .utility) { await VideoPosterMaker.frame(of: url, mime: mime, longSide: longSide) }
        let answer = FirstAnswer<VideoPoster?>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<VideoPoster?, Never>) in
                answer.install(done)
                Task.detached { answer.give(await work.value) }
                Task.detached {
                    try? await Task.sleep(nanoseconds: UInt64(timeLimit * 1_000_000_000))
                    work.cancel()
                    answer.give(nil)
                }
            }
        } onCancel: {
            work.cancel()
            answer.give(nil)
        }
    }

    private static func frame(of url: URL, mime: String?, longSide: Int) async -> VideoPoster? {
        #if DEBUG
        if posterStallForTesting > 0 { try? await Task.sleep(nanoseconds: UInt64(posterStallForTesting * 1_000_000_000)) }
        #endif
        if Task.isCancelled { return nil }
        let asset = AVURLAsset(url: url, options: mime.map { [AVURLAssetOverrideMIMETypeKey: $0] } ?? [:])
        guard let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else { return nil }
        let duration = (try? await asset.load(.duration)).map(CMTimeGetSeconds).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let generator = AVAssetImageGenerator(asset: asset)
        // As the player shows it: a portrait video stands upright.
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: longSide, height: longSide)
        let second = VideoPosterPolicy.frameTime(duration: duration)
        let tolerance = second == 0 ? CMTime.zero : CMTime(seconds: 0.25, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        var image: CGImage?
        do {
            image = try await generator.image(at: CMTime(seconds: second, preferredTimescale: 600)).image
        } catch {
            // A frame at one second that cannot be had: the first one.
            if second > 0, !Task.isCancelled {
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                image = try? await generator.image(at: .zero).image
            }
        }
        guard let image, !Task.isCancelled, let jpeg = jpeg(image) else { return nil }
        return VideoPoster(jpeg: jpeg, width: image.width, height: image.height, seconds: duration)
    }

    /// A JPEG of the pixels alone: no properties are given, so none is written
    /// (no location, no camera, no orientation tag: the pixels stand upright).
    static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: VideoPosterPolicy.quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

/// The first answer of several, given once (the others are dropped).
final class FirstAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var early: Value?
    private var given = false

    func install(_ continuation: CheckedContinuation<Value, Never>) {
        lock.lock()
        if given, let early {
            lock.unlock()
            continuation.resume(returning: early)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func give(_ value: Value) {
        lock.lock()
        guard !given else { lock.unlock(); return }
        given = true
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: value)
        } else {
            early = value
            lock.unlock()
        }
    }
}

/// Where a kept video's poster is: beside the video in the vault
/// (`<file>.poster.jpg` and `<file>.poster.json`, the duration and size). A
/// vault file's name never holds a dot (`StableName`), so no file of a row
/// can carry these names. A poster goes with its video: an erase removes the
/// chat's folder, posters and all, and none is written after (`store`).
enum VideoPosterStore {
    static func imageURL(for file: URL) -> URL { URL(fileURLWithPath: file.path + VaultSidecars.posterImage) }
    static func infoURL(for file: URL) -> URL { URL(fileURLWithPath: file.path + VaultSidecars.posterInfo) }

    /// The kept poster of `file`, or nil (none, or not whole).
    static func cached(for file: URL) -> VideoPoster? {
        guard let info = try? Data(contentsOf: infoURL(for: file)),
              let decoded = try? JSONDecoder().decode(VideoPoster.Info.self, from: info),
              let jpeg = try? Data(contentsOf: imageURL(for: file)), !jpeg.isEmpty else { return nil }
        return VideoPoster(jpeg: jpeg, width: decoded.width, height: decoded.height, seconds: decoded.seconds)
    }

    /// Keeps `poster` beside `file`, if `file` is still there: under the
    /// gate an erase holds (`NamedCopies.withoutErase`), so a poster made
    /// while its chat was erased is not kept. (Codex round 1, R1) `erases`:
    /// the erases counted when the work began (`NamedCopies.eraseCount`); a
    /// poster begun before an erase is not kept even when a video is at the
    /// same place again (it may be another). Nil: no such check (the tests'
    /// direct calls). The JPEG first, then its info: a poster is whole only
    /// with both. True: kept.
    @discardableResult
    static func store(_ poster: VideoPoster, for file: URL, erases: UInt64? = nil) -> Bool {
        NamedCopies.withoutErase { now in
            if let erases, erases != now { return false }
            guard FileManager.default.fileExists(atPath: file.path) else { return false }
            let info = VideoPoster.Info(width: poster.width, height: poster.height, seconds: poster.seconds)
            guard let encoded = try? JSONEncoder().encode(info) else { return false }
            do {
                try poster.jpeg.write(to: imageURL(for: file), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                try encoded.write(to: infoURL(for: file), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                return true
            } catch {
                try? FileManager.default.removeItem(at: imageURL(for: file))
                try? FileManager.default.removeItem(at: infoURL(for: file))
                return false
            }
        }
    }
}

/// The posters the chat shows: from memory, else from beside the file, else
/// made (once per file at a time) and kept. A file that gave none is not
/// tried again until the app starts again or a vault is erased.
///
/// (Codex round 1, R1) everything held is stamped with the erases counted
/// when its work began (`NamedCopies.eraseCount`, counted under the erase's
/// gate as it begins, so at once): a poster in memory, a file that gave
/// none and work still running count only while no erase has begun since.
/// A result is handed out (to the one who asked and to whoever joined) only
/// if no erase began while it was made, and kept only with its stamp: an
/// erased video's poster is never shown for what is kept at the same place
/// afterwards, whether or not the notice below has emptied the memory yet.
actor VideoPosters {
    static let shared = VideoPosters()

    static let memoryLimit = 200
    private var memory: [String: (erases: UInt64, poster: VideoPoster)] = [:]
    private let observer: NSObjectProtocol?

    /// Every erase of a vault also empties the memory (the files are gone; the
    /// stamps already keep what is held from being used). `forgetsOnErase`
    /// false: the unit tests' way to see that the stamps alone suffice.
    init(forgetsOnErase: Bool = true) {
        let forgetting = ForgetBox()
        observer = forgetsOnErase
            ? NotificationCenter.default.addObserver(forName: .vaultErased, object: nil, queue: nil) { _ in
                Task { await forgetting.target?.forget() }
            }
            : nil
        forgetting.target = self
    }

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }

    private final class ForgetBox: @unchecked Sendable {
        weak var target: VideoPosters?
    }
    private var failed: [String: UInt64] = [:]
    private var running: [String: (erases: UInt64, task: Task<VideoPoster?, Never>)] = [:]

    /// The poster of the kept video at `file` (of type `mime`), or nil (the plain row).
    func poster(for file: URL, mime: String? = nil) async -> VideoPoster? {
        let key = file.standardizedFileURL.path
        let erases = NamedCopies.eraseCount
        // A video no longer kept (its chat erased) has no poster.
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        if let known = memory[key] {
            if known.erases == erases { return known.poster }
            memory[key] = nil
        }
        if let at = failed[key] {
            if at == erases { return nil }
            failed[key] = nil
        }
        let task: Task<VideoPoster?, Never>
        let owner: Bool
        if let run = running[key], run.erases == erases {
            task = run.task
            owner = false
        } else {
            task = Task.detached(priority: .utility) { () -> VideoPoster? in
                if let kept = VideoPosterStore.cached(for: file) { return kept }
                guard let made = await VideoPosterMaker.make(from: file, mime: mime) else { return nil }
                #if DEBUG
                VideoPosterMaker.posterBeforeStoreForTesting?()
                #endif
                // Kept only while the video is and no erase has begun since the
                // work did (an erase in between keeps none).
                if VideoPosterStore.store(made, for: file, erases: erases) { return made }
                // Not kept because the disk refused: shown, if still valid (below).
                return made
            }
            running[key] = (erases, task)
            owner = true
        }
        let result = await task.value
        if owner, running[key]?.task == task { running[key] = nil }
        // Handed out only if no erase began while it was made, and only while
        // the video is there (to the one who asked and to whoever joined).
        guard NamedCopies.eraseCount == erases, FileManager.default.fileExists(atPath: file.path) else { return nil }
        if owner {
            if let result {
                // At most `memoryLimit` in memory (the rest is read again from beside its video).
                if memory[key] == nil, memory.count >= Self.memoryLimit, let any = memory.keys.first { memory[any] = nil }
                memory[key] = (erases, result)
            } else {
                failed[key] = erases
            }
        }
        return result
    }

    #if DEBUG
    /// Test only (the unit tests): how many posters memory holds.
    var countForTesting: Int { memory.count }
    #endif

    /// Forgets what memory holds (an erase: the files are gone). Work still
    /// running is left to end: its stamp keeps its result from being used.
    func forget() {
        memory.removeAll()
        failed.removeAll()
    }
}
