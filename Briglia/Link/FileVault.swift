import BrigliaLink
import Foundation

// Files kept on the phone (the app's fifth slice; the CLI's stage S10).
//
// A file the computer sends is kept here once it was fetched, its hash
// checked and decrypted; only then is it acknowledged. A file the user sends
// is sealed, and its stored (encrypted) bytes kept here until the computer
// has it (its upload record, `FileOutbox`). Every file is under the chat's
// assistant: erasing a chat erases its files.

/// What a file row says (the `text` of a `.file` row, JSON): what to show,
/// never a key. The bytes, when kept, are in the vault under the row's id.
struct FileInfo: Equatable, Sendable, Codable {
    var name: String
    var mime: String
    /// `voice`, `photo` or `file` (the `as` tag; nil when the sender gave none).
    var kind: String?
    /// The plain size, when known.
    var size: Int64?
    /// Outgoing: the caption's item id this file belongs to (`of`).
    var of: String?

    var encoded: String {
        guard let data = try? JSONEncoder().encode(self), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    static func decoded(_ text: String) -> FileInfo? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(FileInfo.self, from: data)
    }

    /// A photo the app shows as one: the sender said so, or the type is an
    /// image type the app reads (as the CLI decides without the tag).
    var isPhoto: Bool {
        if let kind { return kind == "photo" }
        return ["image/jpeg", "image/png", "image/heic", "image/gif", "image/webp"].contains(mime.lowercased())
    }

    var isVoice: Bool { kind == "voice" }
}

/// Where the phone keeps files: by chat (assistant, then wipe generation,
/// as the chat's rows are), then by row. Every write is durable when it
/// returns, or it throws.
protocol FileVault: AnyObject, Sendable {
    /// Keeps the bytes of a row's file (replacing nothing: a kept file stays).
    func keep(_ bytes: [UInt8], scope: ChatScope, id: String) throws
    /// The kept file's place, or nil when there is none.
    func url(scope: ChatScope, id: String) -> URL?
    func has(scope: ChatScope, id: String) -> Bool
    /// Every file of an assistant's chats (`before`: only of wipe
    /// generations before it, as `ChatStore.erase(assistant:before:)`).
    func erase(assistant: String, before: Int64?) throws
    /// (Round 2, RR2) a kept file is durable: its folder's flush succeeds.
    /// `has` only says the name is visible; before a file is acknowledged on
    /// a name found, this is asked. Throws when it cannot be established.
    func settle(scope: ChatScope, id: String) throws
}

/// Files in memory: the default of a host's configuration (which reaches no
/// file host at all) and of tests that do not look at the disk. The URL a
/// screen would open is a temporary copy.
final class MemoryFileVault: FileVault, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: [UInt8]] = [:]
    /// Tests: the next keeps throw.
    private var failing = 0

    private func key(_ scope: ChatScope, _ id: String) -> String { "\(scope.assistant)/\(scope.wipe)/\(id)" }

    func failNextKeeps(_ count: Int) { lock.withLock { failing = count } }

    func keep(_ bytes: [UInt8], scope: ChatScope, id: String) throws {
        try lock.withLock {
            if failing > 0 {
                failing -= 1
                throw CocoaError(.fileWriteUnknown)
            }
            if files[key(scope, id)] == nil { files[key(scope, id)] = bytes }
        }
    }

    func bytes(scope: ChatScope, id: String) -> [UInt8]? { lock.withLock { files[key(scope, id)] } }

    /// The temporary copy a kept file's URL points at.
    private func place(_ name: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("briglia-vault-" + StableName.safe(name))
    }

    /// (Build 3, Codex round 2, R1) the copy is written under the gate an
    /// erase holds (`NamedCopies.withoutErase`), and only while the file is
    /// kept: an erase cannot happen between finding the bytes and writing
    /// them, so no copy of an erased file is made after the erase removed
    /// the copies.
    func url(scope: ChatScope, id: String) -> URL? {
        NamedCopies.withoutErase { _ in
            guard let bytes = bytes(scope: scope, id: id) else { return nil }
            let place = place(key(scope, id))
            try? Data(bytes).write(to: place, options: .atomic)
            return place
        }
    }

    func has(scope: ChatScope, id: String) -> Bool { bytes(scope: scope, id: id) != nil }

    /// Memory has no folder to flush: a kept file is settled.
    func settle(scope: ChatScope, id: String) throws {
        guard has(scope: scope, id: id) else { throw CocoaError(.fileNoSuchFile) }
    }

    func erase(assistant: String, before: Int64?) throws {
        // (Media slice) no named copy outlives an erase: swept, and none made
        // until the files are gone (`NamedCopies.erasing`).
        NamedCopies.erasing {
            let erased: [String] = lock.withLock {
                let kept = files.filter { name, _ in
                    let parts = name.split(separator: "/")
                    guard parts.count == 3, parts[0] == Substring(assistant) else { return true }
                    guard let before else { return false }
                    return (Int64(parts[1]) ?? 0) >= before
                }
                let gone = files.keys.filter { kept[$0] == nil }
                files = kept
                return gone
            }
            // (Build 3, Codex round 2, R1) an erased file's temporary copy and
            // the posters made beside it go too (the disk vault's go with
            // their chat's folder): none is read again, by a URL still held
            // or by a file kept later at the same place.
            for name in erased {
                let copy = place(name)
                try? FileManager.default.removeItem(at: copy)
                for suffix in VaultSidecars.suffixes {
                    try? FileManager.default.removeItem(at: URL(fileURLWithPath: copy.path + suffix))
                }
            }
        }
    }

    var count: Int { lock.withLock { files.count } }
}

/// The app's files, in its container: Application Support/files/<assistant>/<id>,
/// complete protection until the first unlock, never in a backup.
///
/// (Round 1, R5) every change is durable when it returns, or it throws: a
/// file is written beside its place, flushed, renamed and its folder
/// flushed (`DurableFile.write`); a file that is there already is only
/// returned once its folder's flush succeeded (a keep that renamed and
/// failed at the flush is made durable by the next one); an erase flushes
/// the folder it removed from. The flush failures are checked (`flush`:
/// the tests make it fail).
final class DiskFileVault: FileVault, @unchecked Sendable {
    let directory: URL
    private let lock = NSLock()
    /// The folder's flush (the tests make it fail).
    var flush: (URL) throws -> Void = DurableFile.flushDirectory

    init(directory: URL) { self.directory = directory }

    static func appDefault() -> DiskFileVault {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return DiskFileVault(directory: base.appendingPathComponent("files", isDirectory: true))
    }

    private func folder(_ assistant: String) -> URL {
        directory.appendingPathComponent(StableName.safe(assistant), isDirectory: true)
    }

    private func folder(_ scope: ChatScope) -> URL {
        folder(scope.assistant).appendingPathComponent("w\(scope.wipe)", isDirectory: true)
    }

    private func place(_ scope: ChatScope, _ id: String) -> URL {
        folder(scope).appendingPathComponent(StableName.safe(id), isDirectory: false)
    }

    /// Owner-only, readable after the first unlock, never in a backup; the
    /// vault's own folder too.
    private func prepare(_ url: URL) throws {
        try DurableFile.prepareDirectory(directory)
        try DurableFile.prepareDirectory(url)
    }

    func keep(_ bytes: [UInt8], scope: ChatScope, id: String) throws {
        try lock.withLock {
            let target = place(scope, id)
            let folderURL = folder(scope)
            if FileManager.default.fileExists(atPath: target.path) {
                // Kept before, perhaps by a keep that failed at the flush.
                try flush(folderURL)
                return
            }
            try prepare(folderURL)
            // What an interrupted keep of this file left beside it goes first.
            try DurableFile.removeAbandoned(beside: target, flush: flush)
            try DurableFile.write(bytes, to: target, flushDirectory: flush)
        }
    }

    func url(scope: ChatScope, id: String) -> URL? {
        let target = place(scope, id)
        return FileManager.default.fileExists(atPath: target.path) ? target : nil
    }

    func has(scope: ChatScope, id: String) -> Bool { url(scope: scope, id: id) != nil }

    /// (Round 2, RR2) the file is there and its folder's flush succeeds now
    /// (a keep that renamed and failed at the flush is made durable here, or
    /// this throws).
    func settle(scope: ChatScope, id: String) throws {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: place(scope, id).path) else { throw CocoaError(.fileNoSuchFile) }
            try flush(folder(scope))
        }
    }

    func erase(assistant: String, before: Int64?) throws {
        // (Build 3) the posters shown from memory go too (those beside the
        // videos go with the chat's folder below): said to whoever listens
        // (`VideoPosters`; the link layer does not know the screens' types).
        defer { NotificationCenter.default.post(name: .vaultErased, object: nil) }
        // (Media slice) every named copy a viewer, Quick Look or the share
        // sheet was given goes first: none is readable after its chat is
        // erased (also an open viewer's of another chat: it shows nothing more).
        // None is made until the files are gone (`NamedCopies.erasing`).
        try NamedCopies.erasing {
            try lock.withLock {
                let target = folder(assistant)
                guard FileManager.default.fileExists(atPath: target.path) else {
                    // Nothing left: the removal of an earlier erase may not be on
                    // the disk yet (its flush failed), so the parent is flushed,
                    // when there is one (a vault that never kept a file has no
                    // folder at all: nothing to erase, nothing to flush).
                    if FileManager.default.fileExists(atPath: directory.path) { try flush(directory) }
                    return
                }
                guard let before else {
                    try FileManager.default.removeItem(at: target)
                    try flush(directory)
                    return
                }
                for name in try FileManager.default.contentsOfDirectory(atPath: target.path) {
                    guard name.hasPrefix("w"), let wipe = Int64(name.dropFirst()), wipe < before else { continue }
                    try FileManager.default.removeItem(at: target.appendingPathComponent(name, isDirectory: true))
                }
                try flush(target)
            }
        }
    }
}

/// (Build 3) the files the app keeps beside a vault file (a video's poster,
/// `VideoPosterStore`): named here, where the in-memory vault's erase removes
/// them (the link layer's own tests build this file without the posters').
enum VaultSidecars {
    static let posterImage = ".poster.jpg"
    static let posterInfo = ".poster.json"
    static let suffixes = [posterImage, posterInfo]
}

extension Notification.Name {
    /// (Build 3) a vault erased an assistant's files (all, or of older wipe generations).
    static let vaultErased = Notification.Name("briglia.vaultErased")
}

/// Names on the disk from ids: letters, digits, `-` and `_`; anything else
/// is hashed, so an id can never name another place.
enum StableName {
    static func safe(_ text: String) -> String {
        let allowed = text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5a).contains($0) || (0x61...0x7a).contains($0) || $0 == 0x2d || $0 == 0x5f }
        if allowed, !text.isEmpty, text.utf8.count <= 128 { return text }
        return "h" + BlobCipher.sha256Hex(Array(text.utf8))
    }
}

/// Where a link's files come from and go to: the Blossom client and the
/// hosts the phone uploads to, and the vault.
struct FileConfiguration: Sendable {
    var blossom: BlossomClient
    /// The hosts a file is uploaded to, in order; the first two that accept.
    var hosts: [String]
    var vault: any FileVault
    /// (Sending) the uploads made and not deleted.
    var ledger: any UploadLedger = MemoryUploadLedger()
    /// How often a file still being fetched is tried again (one step longer
    /// per failure, the last for ever).
    var fetchRetryMilliseconds: [Int64] = [5_000, 30_000, 120_000, 600_000]
    /// (Round 2, RR3) DELETEs of an upload whose outcome is not known: one
    /// step longer per attempt, the last for ever, until the 72-hour sweep's
    /// final DELETE.
    var deleteRetryMilliseconds: [Int64] = [60_000, 300_000, 1_800_000, 7_200_000, 43_200_000]
    /// How long a file that has to be uploaded waits for a connection.
    var connectionWaitMilliseconds: Int64 = 4_000

    /// Production: https only, the default hosts, the app's container.
    static func production() -> FileConfiguration {
        FileConfiguration(blossom: .production, hosts: BlossomClient.defaultHosts, vault: DiskFileVault.appDefault(), ledger: DiskUploadLedger.appDefault())
    }
}

/// What becomes of one file of the assistant's stream (S10's rules, the
/// phone's side): inline content decoded; then the URL and its fallbacks in
/// order. Kept only when `BlobCipher.decrypt` agrees (the stored hash, the
/// tag, the plain hash).
enum FileFetch {
    enum Outcome: Equatable, Sendable {
        case kept([UInt8])
        /// Not now: no host answered, or the blob is gone where the computer
        /// may upload it again (S10 §5, step 5). Tried again later.
        case notNow
        /// Never: too large, every address refused, or bytes that do not
        /// decrypt on every URL. The row says it, and it is acknowledged.
        case giveUp(String)
    }

    static func fetch(_ description: DirectMessage.FileDescription, inline: String?, blossom: BlossomClient) async -> Outcome {
        if let inline {
            guard let stored = BlobCipher.fromBase64(inline), stored.count <= BlossomClient.maximumInlineBytes,
                  let plain = try? BlobCipher.decrypt(stored, description: description) else { return .giveUp("corrupt") }
            return .kept(plain)
        }
        if let size = description.encryptedSize, size > Int64(BlossomClient.maximumStoredBytes) { return .giveUp("too_large") }
        var later = false
        var everyAddressRefused = true
        for url in [description.url] + description.fallbackURLs {
            switch await blossom.download(url, maximumBytes: BlossomClient.maximumStoredBytes) {
            case .bytes(let stored):
                everyAddressRefused = false
                if let plain = try? BlobCipher.decrypt(stored, description: description) { return .kept(plain) }
            case .gone, .unavailable:
                everyAddressRefused = false
                later = true
            case .tooLarge:
                return .giveUp("too_large")
            case .refusedAddress:
                continue
            }
        }
        if everyAddressRefused { return .giveUp("address") }
        return later ? .notNow : .giveUp("corrupt")
    }
}
