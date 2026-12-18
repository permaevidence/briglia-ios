import Foundation
import UniformTypeIdentifiers

/// (Media slice) what a viewer, Quick
/// Look and the share sheet are given: a copy of a kept file under its own
/// name and extension. The vault keeps a row's file under the row's id, with
/// no extension (`FileVault`): handed as it is, Quick Look showed the id and
/// "data", not the picture. The vault itself is unchanged.
///
/// Each copy is in a folder of its own under the app's temporary directory
/// (`tmp/briglia-open/<uuid>/<name>`; a clone on APFS, so no second copy of
/// the bytes is written). A copy goes:
/// - when what showed it closes (`discard`, by the viewer and the preview);
/// - with every erase of the vault (`FileVault.erase` sweeps them all), so no
///   copy of a file is readable after its chat is deleted or its pairing is
///   removed and erased;
/// - at every launch (`sweep`), whatever a crash left.
///
/// (Codex round 1, R3) making a copy and an erase share one gate: an erase
/// sweeps the copies and removes the vault's files under it, and a copy is
/// made under it, so none can be made between the sweep and the removal of
/// its source (it is made before, and swept; or after, and its source is
/// gone).
enum NamedCopies {
    private static let gate = NSLock()
    /// (Build 3, video posters; Codex round 1, R1) how many erases there have
    /// been in this process, counted under the gate as each begins: work
    /// begun before an erase (a video poster) knows it is stale, at once,
    /// whatever has been kept at the same place since.
    nonisolated(unsafe) private static var erases: UInt64 = 0
    #if DEBUG
    /// Test only (the unit tests): called inside an erase, after the sweep
    /// and before the vault's files go. Nothing in the app sets it.
    nonisolated(unsafe) static var afterSweepForTesting: (() -> Void)?
    #endif

    static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("briglia-open", isDirectory: true)
    }

    /// The name a copy carries: the sender's name, made safe for a file
    /// (no folder separator, no leading dot, at most 120 characters before
    /// the extension), with the extension of its type when it has none.
    static func displayName(_ name: String, mime: String) -> String {
        var base = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasPrefix(".") { base.removeFirst() }
        if base.isEmpty { base = "file" }
        var ext = (base as NSString).pathExtension
        var stem = (base as NSString).deletingPathExtension
        if ext.isEmpty { ext = UTType(mimeType: mime)?.preferredFilenameExtension ?? "" }
        if ext.count > 16 { ext = String(ext.prefix(16)) }
        if stem.count > 120 { stem = String(stem.prefix(120)) }
        return ext.isEmpty ? stem : stem + "." + ext
    }

    /// A named copy of `source` (a kept file). Throws when it cannot be made.
    static func make(from source: URL, name: String, mime: String) throws -> URL {
        gate.lock()
        defer { gate.unlock() }
        let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(displayName(name, mime: mime), isDirectory: false)
        do {
            try FileManager.default.copyItem(at: source, to: target)
            // As the vault's own files: readable after the first unlock only
            // (the app's default class already; said again, best effort: the
            // simulator has no data protection).
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                   ofItemAtPath: target.path)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return target
    }

    /// The copy's folder goes (nothing outside `directory` is touched).
    static func discard(_ copy: URL) {
        let folder = copy.deletingLastPathComponent()
        guard folder.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Every copy goes (a launch).
    static func sweep() {
        gate.withLock { try? FileManager.default.removeItem(at: directory) }
    }

    /// An erase of the vault: every copy goes, then `body` removes the
    /// vault's files, with no copy made in between (the gate is held).
    static func erasing<T>(_ body: () throws -> T) rethrows -> T {
        gate.lock()
        defer { gate.unlock() }
        erases &+= 1
        try? FileManager.default.removeItem(at: directory)
        #if DEBUG
        afterSweepForTesting?()
        #endif
        return try body()
    }

    /// (Build 3, video posters) `body` runs under the gate an erase holds,
    /// given the erases counted so far: a poster written beside a kept video
    /// (`VideoPosterStore.store`) is written before an erase (and removed with
    /// its chat's folder) or after it, and then (Codex round 1, R1) not at
    /// all: it was made before, from what was kept then, even when a video is
    /// at the same place now.
    static func withoutErase<T>(_ body: (_ erases: UInt64) throws -> T) rethrows -> T {
        gate.lock()
        defer { gate.unlock() }
        return try body(erases)
    }

    /// (Build 3; Codex round 1, R1) the erases counted so far (see `erases`).
    static var eraseCount: UInt64 { gate.withLock { erases } }

    /// The copies there are now (the tests count them).
    static func count() -> Int {
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return folders.count
    }
}
