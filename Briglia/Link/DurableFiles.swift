import BrigliaLink
import Foundation

/// Files the link layer must be able to trust: a write either replaced the
/// whole file and is on the disk when the call returns, or it threw.
enum DurableFile {
    struct Failure: Error {
        let step: String
        let code: Int32
    }

    /// Reads a file. One that is not there is `absent`; anything else that
    /// keeps it from being read is `unreadable`.
    static func read(_ url: URL) -> Stored<[UInt8]> {
        var information = stat()
        if lstat(url.path, &information) != 0 { return errno == ENOENT ? .absent : .unreadable }
        guard let data = try? Data(contentsOf: url) else { return .unreadable }
        return .value(Array(data))
    }

    /// The names of the temporary copies `write` makes beside `url`: they
    /// begin and end like this, with a UUID in between.
    static func temporaryPrefix(of url: URL) -> String { ".\(url.lastPathComponent)." }
    static let temporarySuffix = ".tmp"

    /// Replaces `url` with `bytes`: a new file beside it (owner-only),
    /// flushed to the disk, renamed over it, and the directory flushed.
    ///
    /// The temporary copy is removed when the write fails (that removal is
    /// not checked, and is not flushed). When the app is ended in the
    /// middle, nothing removes it: it stays beside the file, with whatever
    /// was written of the document. Both are `removeAbandoned`'s work: at
    /// every start, with every erase, and after every write that failed.
    /// A write that fails at the directory's flush has replaced the file;
    /// the caller reads the file back, and the same sweep flushes the
    /// directory.
    static func write(_ bytes: [UInt8], to url: URL, flushDirectory flushFolder: (URL) throws -> Void = DurableFile.flushDirectory) throws {
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(temporaryPrefix(of: url) + UUID().uuidString + temporarySuffix)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw Failure(step: "create", code: errno) }
        var done = false
        defer { if !done { unlink(temporary.path) } }
        do {
            defer { close(descriptor) }
            var offset = 0
            while offset < bytes.count {
                let written = bytes[offset...].withUnsafeBytes { Foundation.write(descriptor, $0.baseAddress, $0.count) }
                guard written > 0 else { throw Failure(step: "write", code: errno) }
                offset += written
            }
            try flush(descriptor)
        }
        guard rename(temporary.path, url.path) == 0 else { throw Failure(step: "rename", code: errno) }
        done = true
        try flushFolder(directory)
    }

    /// Removes every temporary copy a `write` to `url` left beside it when
    /// it was cut (the app ended between creating the copy and renaming or
    /// removing it). Such a copy is an ordinary file that holds the
    /// document, or part of it. Durable when it returns; throws when one
    /// of them could not be removed. The app is the only writer of its
    /// directory, and it writes one file at a time: whatever carries these
    /// names when this is called belongs to no write that is still going.
    ///
    /// **The directory is flushed every time**, also when no such name is
    /// found: a call before this one may have removed the names and failed
    /// at this very flush, and "nothing left to remove" is not "the removal
    /// is on the disk" (`remove` below does the same). `flush` is the
    /// directory's flush (the tests make it fail).
    static func removeAbandoned(beside url: URL, flush: (URL) throws -> Void = DurableFile.flushDirectory) throws {
        let directory = url.deletingLastPathComponent()
        var information = stat()
        if lstat(directory.path, &information) != 0, errno == ENOENT { return }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch {
            throw Failure(step: "list directory", code: EIO)
        }
        let prefix = temporaryPrefix(of: url)
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(temporarySuffix) {
            if unlink(directory.appendingPathComponent(name).path) != 0, errno != ENOENT { throw Failure(step: "unlink", code: errno) }
        }
        try flush(directory)
    }

    /// Removes a file durably. Removing what is not there succeeds.
    static func remove(_ url: URL) throws {
        if unlink(url.path) != 0, errno != ENOENT { throw Failure(step: "unlink", code: errno) }
        try flushDirectory(url.deletingLastPathComponent())
    }

    /// To the disk, not only to the drive's cache, where the system can.
    private static func flush(_ descriptor: Int32) throws {
        if fcntl(descriptor, F_FULLFSYNC) == 0 { return }
        guard fsync(descriptor) == 0 else { throw Failure(step: "fsync", code: errno) }
    }

    static func flushDirectory(_ directory: URL) throws {
        let descriptor = open(directory.path, O_RDONLY)
        guard descriptor >= 0 else { throw Failure(step: "open directory", code: errno) }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw Failure(step: "fsync directory", code: errno) }
    }

    /// The directory the link layer keeps its files in: created owner-only,
    /// readable after the first unlock (so a notification extension can
    /// write later), and **kept out of iCloud and computer backups** (a
    /// backup would hold the chat outside the end-to-end encryption, plan §8).
    static func prepareDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = directory
        try mutable.setResourceValues(values)
    }
}

/// The link's file as the app keeps it: BrigliaLink's storage, and the
/// housekeeping the app owes around it.
///
/// The link's file is not only positions and keys: every text the
/// assistant has not answered yet is in it, in the clear (the items of the
/// phone's stream). It is private chat content, like the chat's database,
/// and so is every copy of it.
protocol PhoneLinkFiles: LinkStorage {
    /// Removes what a write that was cut left beside the link's file.
    /// Durable when it returns; throws when it could not be done.
    func removeAbandonedWrites() throws
}

/// The link's own file (`app-link.json`), in the directory of its pairing.
struct FileLinkStorage: PhoneLinkFiles {
    let directory: URL
    /// The directory's flush after a removal (the tests make it fail).
    var flush: @Sendable (URL) throws -> Void = { try DurableFile.flushDirectory($0) }

    func removeAbandonedWrites() throws {
        try DurableFile.removeAbandoned(beside: directory.appendingPathComponent(LinkFile.app.rawValue), flush: flush)
    }

    func load(_ file: LinkFile) -> LinkStored {
        switch DurableFile.read(directory.appendingPathComponent(file.rawValue)) {
        case .absent: return .absent
        case .value(let bytes): return .bytes(bytes)
        case .unreadable: return .unreadable
        }
    }

    mutating func save(_ file: LinkFile, _ bytes: [UInt8]) throws {
        try DurableFile.write(bytes, to: directory.appendingPathComponent(file.rawValue))
    }
}

/// The link's file when the directory it lives in could not be prepared:
/// nothing can be read and nothing is written. It is never "no pairing".
struct UnavailableLinkStorage: PhoneLinkFiles {
    func removeAbandonedWrites() throws { throw DurableFile.Failure(step: "directory", code: ENOENT) }
    func load(_ file: LinkFile) -> LinkStored { .unreadable }
    mutating func save(_ file: LinkFile, _ bytes: [UInt8]) throws { throw DurableFile.Failure(step: "directory", code: ENOENT) }
}
