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
    /// Additional slots always have a document, including before pairing.
    var requiresDocument = false
    /// The directory's flush after a removal (the tests make it fail).
    var flush: @Sendable (URL) throws -> Void = { try DurableFile.flushDirectory($0) }

    func removeAbandonedWrites() throws {
        try DurableFile.removeAbandoned(beside: directory.appendingPathComponent(LinkFile.app.rawValue), flush: flush)
    }

    func load(_ file: LinkFile) -> LinkStored {
        switch DurableFile.read(directory.appendingPathComponent(file.rawValue)) {
        case .absent: return requiresDocument && file == .app ? .unreadable : .absent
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

// MARK: Link slots

/// Slot zero predates the catalog. It can be paired again with another
/// assistant. Each additional slot belongs to one public key for life.
enum LinkSlot: Hashable, Sendable {
    case legacy
    case additional(LinkPublicKey)

    var assistant: LinkPublicKey? {
        if case .additional(let key) = self { return key }
        return nil
    }

    var id: String {
        guard let assistant else { return "slot-0" }
        return "slot-" + BlobCipher.sha256Hex(Array(assistant.hex.utf8))
    }

    var account: String { id + ".device-key" }
}

/// Everything a host opens together. No path is taken from a pairing
/// name, a catalog filename or a caller-supplied path component.
struct LinkStores {
    let slot: LinkSlot
    let keys: any PhoneKeyStore
    var storage: any PhoneLinkFiles
    var chat: any ChatStore
    let vault: DiskFileVault
    let ledger: DiskUploadLedger
    let catalogAvailable: Bool
    #if DEBUG
    var loopbackFiles = false
    #endif

    fileprivate init(slot: LinkSlot, keys: any PhoneKeyStore, directory: URL, files: URL, catalogAvailable: Bool) {
        self.slot = slot
        let link = FileLinkStorage(directory: directory, requiresDocument: slot != .legacy)
        let database = SQLiteChatStore(url: directory.appendingPathComponent("chat.sqlite"), slot: slot)
        if slot == .legacy {
            self.keys = keys
        } else {
            self.keys = SlotKeys(inner: keys, database: database, link: link)
        }
        storage = link
        chat = database
        vault = DiskFileVault(directory: files)
        ledger = DiskUploadLedger(url: files.appendingPathComponent("uploads.json"))
        self.catalogAvailable = catalogAvailable
    }

    /// Only for a failure to prepare the original directory itself.
    static func unavailable() -> LinkStores {
        let nowhere = URL(fileURLWithPath: "/dev/null/briglia-link-unavailable")
        var stores = LinkStores(slot: .legacy, keys: UnavailableKeys(), directory: nowhere, files: nowhere, catalogAvailable: false)
        stores.storage = UnavailableLinkStorage()
        return stores
    }

    private final class UnavailableKeys: PhoneKeyStore {
        func load() -> Stored<LinkSecretKey> { .unreadable }
        func save(_ key: LinkSecretKey) throws { throw LinkSlotFactory.Failure.unavailable }
        func delete() throws { throw LinkSlotFactory.Failure.unavailable }
    }

    /// A valid but unrelated Keychain value must not resume a pairing.
    /// An interruption between the two saves can only leave an unpaired
    /// document. Another pairing attempt can safely replace that key.
    private final class SlotKeys: PhoneKeyStore {
        let inner: any PhoneKeyStore
        let database: SQLiteChatStore
        let link: FileLinkStorage

        init(inner: any PhoneKeyStore, database: SQLiteChatStore, link: FileLinkStorage) {
            self.inner = inner
            self.database = database
            self.link = link
        }

        func load() -> Stored<LinkSecretKey> {
            let result = inner.load()
            guard let document = LinkFileProbe.read(link.load(.app)) else { return .unreadable }
            if document.paired {
                guard case .value(let key) = result, (try? database.matchesDevice(key.publicKey.hex)) == true else {
                    return .unreadable
                }
            }
            return result
        }

        func save(_ key: LinkSecretKey) throws {
            try inner.save(key)
            try database.recordDevice(key.publicKey.hex)
        }

        func delete() throws { try inner.delete() }
    }

    func host(configuration: PhoneHost.Configuration, factory: any RelaySocketFactory,
              clock: any LinkClock = SystemLinkClock(), report: @escaping @Sendable (PhoneHost.Update) -> Void) -> PhoneHost {
        var configuration = configuration
        configuration.slot = slot
        configuration.files.vault = vault
        configuration.files.ledger = ledger
        #if DEBUG
        if loopbackFiles { configuration.files.ledger = MemoryUploadLedger() }
        #endif
        return PhoneHost(keys: keys, storage: storage, chat: chat, factory: factory, clock: clock,
                         configuration: configuration, report: report)
    }
}

/// One writer (the app). Serialize even different instances, always
/// re-reading the catalog under the lock. Nothing caches a failed read.
struct LinkSlotFactory {
    enum Failure: Error { case unavailable, invalidCatalog, inconsistentSlot, unknownSlot, legacyAssistant }
    private static let gate = NSLock()
    private let support: URL
    private let keyStore: (String) -> any PhoneKeyStore
    private let writeCatalog: ([UInt8], URL) throws -> Void

    init(support: URL, keyStore: @escaping (String) -> any PhoneKeyStore,
         writeCatalog: @escaping ([UInt8], URL) throws -> Void = { try DurableFile.write($0, to: $1) }) {
        self.support = support
        self.keyStore = keyStore
        self.writeCatalog = writeCatalog
    }

    static func application() throws -> Self {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return Self(support: base, keyStore: { KeychainPhoneKeyStore(account: $0) })
    }

    private var root: URL { support.appendingPathComponent("Link", isDirectory: true) }
    private var catalog: URL { root.appendingPathComponent("slots") }
    /// What "Remove this computer" still has to do (`ComputerRemovals`).
    /// Never read here: it has no say in which chats there are.
    var removals: URL { root.appendingPathComponent("removals") }
    private func directory(_ slot: LinkSlot) -> URL { root.appendingPathComponent(slot.id, isDirectory: true) }
    private func vault(_ slot: LinkSlot) -> URL {
        (slot == .legacy ? support : directory(slot)).appendingPathComponent("files", isDirectory: true)
    }

    /// The catalog is ancillary to the old link. In particular a failed
    /// migration must never replace a damaged catalog with a one-slot list.
    func openLegacy() throws -> LinkStores {
        try Self.gate.withLock {
            try prepareRoot()
            let available = (try? readCatalog()) != nil
            return try stores(.legacy, catalogAvailable: available)
        }
    }

    func slots() throws -> [LinkSlot] {
        try Self.gate.withLock {
            try prepareRoot()
            return try readCatalog()
        }
    }

    /// Reserve once, including after an ambiguous failure of either
    /// catalog write. A pending reservation has never been handed to a host.
    func reserve(for assistant: LinkPublicKey) throws -> LinkSlot {
        try Self.gate.withLock {
            try prepareRoot()
            let slots = try readCatalog()
            let slot = LinkSlot.additional(assistant)
            try checkLegacy(assistant)
            if slots.contains(slot) {
                try checkFiles(slot)
                return slot
            }
            guard try !exists(directory(slot), folder: true) else { throw Failure.inconsistentSlot }
            try removeLeftoverKey(of: slot)
            try persist(slots, pending: slot)
            try finish(slot, after: slots)
            return slot
        }
    }

    /// iOS keeps an app's keys when the app is deleted, and a backup of the
    /// iPhone brings them back without the links. Such a key belongs to no
    /// chat. Only for a slot that neither the catalog, which was read, nor a
    /// folder knows.
    private func removeLeftoverKey(of slot: LinkSlot) throws {
        let keys = keyStore(slot.account)
        if case .value = keys.load() { try keys.delete() }
        guard case .absent = keys.load() else { throw Failure.unavailable }
    }

    /// Opening a missing or damaged additional slot never creates one
    /// and never falls back to another link.
    func open(_ slot: LinkSlot) throws -> LinkStores {
        guard let assistant = slot.assistant else { return try openLegacy() }
        return try Self.gate.withLock {
            try prepareRoot()
            guard try readCatalog().contains(slot) else { throw Failure.unknownSlot }
            // Slot zero can refuse this one only by holding the same
            // assistant. Its own trouble does not close the other chats.
            do { try checkLegacy(assistant) }
            catch Failure.legacyAssistant { throw Failure.legacyAssistant }
            catch {}
            let stores = try self.stores(slot, catalogAvailable: true)
            var link = PhoneLink(device: assistant, storage: stores.storage)
            link.start()
            guard link.currentPhase != .paused, link.assistant == nil || link.assistant == assistant,
                  link.chatsToErase.allSatisfy({ $0 == assistant }) else { throw Failure.inconsistentSlot }
            switch stores.keys.load() {
            case .unreadable: throw Failure.unavailable
            case .absent where link.assistant != nil: throw Failure.inconsistentSlot
            default: break
            }
            guard case .value(let known) = stores.chat.known(), known.allSatisfy({ $0.assistant == assistant.hex }),
                  case .value(let owed) = stores.chat.owed(), owed.allSatisfy({ $0 == assistant.hex }),
                  case .value(let purges) = stores.chat.purges(), purges.allSatisfy({ $0.assistant == assistant.hex }) else {
                throw Failure.inconsistentSlot
            }
            _ = try stores.ledger.records()
            return stores
        }
    }

    /// The user gives up a slot that can't be read: its chat, its files
    /// and its key are deleted. No host may be running on it. Cut short, it
    /// still can't be opened, and this can be repeated.
    func forget(_ slot: LinkSlot) throws {
        try Self.gate.withLock {
            let folder = directory(slot)
            if slot == .legacy {
                // The place itself stays: the catalog always lists it. The
                // document goes first, so that no pairing outlives its chat.
                try DurableFile.prepareDirectory(folder)
                try remove(folder.appendingPathComponent(LinkFile.app.rawValue))
                for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
                    try remove(folder.appendingPathComponent(name))
                }
                try DurableFile.flushDirectory(folder)
                try remove(vault(slot))
                try DurableFile.flushDirectory(support)
                try keyStore(slot.account).delete()
            } else {
                try prepareRoot()
                guard try readCatalog().contains(slot) else { throw Failure.unknownSlot }
                try remove(folder)
                try DurableFile.flushDirectory(root)
                try keyStore(slot.account).delete()
                try persist(readCatalog().filter { $0 != slot })
            }
        }
    }

    private func remove(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch CocoaError.fileNoSuchFile {}
    }

    /// PhoneLink.start only decodes the document. No effect is run and
    /// no device key is needed to read the current assistant.
    private func checkLegacy(_ assistant: LinkPublicKey) throws {
        let files = FileLinkStorage(directory: directory(.legacy))
        try checkFiles(.legacy)
        var link = PhoneLink(device: assistant, storage: files)
        link.start()
        guard link.currentPhase != .paused else { throw Failure.unavailable }
        guard link.assistant != assistant else { throw Failure.legacyAssistant }
    }

    private func stores(_ slot: LinkSlot, catalogAvailable: Bool) throws -> LinkStores {
        try checkFiles(slot)
        return LinkStores(slot: slot, keys: keyStore(slot.account), directory: directory(slot),
                          files: vault(slot), catalogAvailable: catalogAvailable)
    }

    /// Only ENOENT is absence. Refuse aliases before touching the slot,
    /// including SQLite's companion files and the vault/ledger paths.
    private func exists(_ url: URL, folder: Bool = false) throws -> Bool {
        var info = stat()
        // A trailing slash would make lstat follow a directory symlink.
        var path = url.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return false }
            throw Failure.unavailable
        }
        let type = info.st_mode & mode_t(S_IFMT)
        let valid = folder ? type == mode_t(S_IFDIR) : (type == mode_t(S_IFREG) && info.st_nlink == 1)
        guard valid else { throw Failure.inconsistentSlot }
        return true
    }

    private func prepareRoot() throws {
        _ = try exists(root, folder: true)
        if try !exists(directory(.legacy), folder: true) {
            // Every catalog was created after slot zero. Never silently
            // replace a previously registered directory with a fresh one.
            guard try !exists(catalog) else { throw Failure.inconsistentSlot }
        }
        try DurableFile.prepareDirectory(directory(.legacy))
    }

    private func checkFiles(_ slot: LinkSlot) throws {
        let folder = directory(slot)
        guard try exists(folder, folder: true) else { throw Failure.inconsistentSlot }
        let hasVault = try exists(vault(slot), folder: true)
        _ = try exists(vault(slot).appendingPathComponent("uploads.json"))
        let hasLink = try exists(folder.appendingPathComponent(LinkFile.app.rawValue))
        let hasChat = try exists(folder.appendingPathComponent("chat.sqlite"))
        for suffix in ["-wal", "-shm", "-journal"] {
            if try exists(folder.appendingPathComponent("chat.sqlite" + suffix)), !hasChat { throw Failure.inconsistentSlot }
        }
        let marker = vault(slot).appendingPathComponent("slot")
        if slot == .legacy {
            guard try !exists(marker) else { throw Failure.inconsistentSlot }
        } else {
            guard hasVault, hasLink, hasChat, try exists(marker),
                  case .value(let bytes) = DurableFile.read(marker), bytes == Array(slot.id.utf8) else {
                throw Failure.inconsistentSlot
            }
        }
    }

    // The exact v1 bytes are checksummed. Each line is a canonical public
    // key except the fixed first slot and an optional final reservation.
    // There are no names, secrets, or mutable pairing snapshots here.
    private static let maximumBytes = 1_048_576
    private func encoded(_ slots: [LinkSlot], pending: LinkSlot?) -> [UInt8] {
        var lines = ["briglia-slots-v1"] + slots.map { $0.assistant?.hex ?? "slot-0" }
        if let key = pending?.assistant { lines.append("+" + key.hex) }
        let body = Array((lines.joined(separator: "\n") + "\n").utf8)
        return body + Array(BlobCipher.sha256Hex(body).utf8)
    }

    private func persist(_ slots: [LinkSlot], pending: LinkSlot? = nil) throws {
        let bytes = encoded(slots, pending: pending)
        guard bytes.count <= Self.maximumBytes else { throw Failure.invalidCatalog }
        try writeCatalog(bytes, catalog)
        guard case .value(let saved) = DurableFile.read(catalog), saved == bytes else { throw Failure.unavailable }
    }

    private func readCatalog() throws -> [LinkSlot] {
        try DurableFile.prepareDirectory(root)
        try DurableFile.flushDirectory(support)
        // Also retries the directory flush after rename succeeded but
        // its flush failed. A temporary file alone is never committed.
        try DurableFile.removeAbandoned(beside: catalog)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        let folders = Set(names.filter { $0.lowercased().hasPrefix("slot-") })
        guard try exists(catalog) else {
            guard folders == [LinkSlot.legacy.id] else { throw Failure.invalidCatalog }
            try persist([.legacy])
            return [.legacy]
        }
        var info = stat()
        guard lstat(catalog.path, &info) == 0, info.st_size <= Int64(Self.maximumBytes),
              case .value(let bytes) = DurableFile.read(catalog),
              let text = String(bytes: bytes, encoding: .utf8) else { throw Failure.invalidCatalog }
        let lines = text.components(separatedBy: "\n")
        guard lines.count >= 3, lines[0] == "briglia-slots-v1", lines[1] == "slot-0" else { throw Failure.invalidCatalog }
        var slots = [LinkSlot.legacy]
        var pending: LinkSlot?
        var expected: Set<String> = [LinkSlot.legacy.id]
        for line in lines.dropFirst(2).dropLast() {
            let creating = line.hasPrefix("+")
            let hex = creating ? String(line.dropFirst()) : line
            guard pending == nil, hex.utf8.count == 64, let key = try? LinkPublicKey(hex: hex) else { throw Failure.invalidCatalog }
            let slot = LinkSlot.additional(key)
            guard expected.insert(slot.id).inserted else { throw Failure.invalidCatalog }
            if creating { pending = slot } else { slots.append(slot) }
        }
        // A missing registered folder remains listed. Its own open will
        // refuse it, while the other registered links stay accessible.
        guard bytes == encoded(slots, pending: pending), folders.isSubset(of: expected) else { throw Failure.invalidCatalog }
        if let pending {
            try finish(pending, after: slots)
            slots.append(pending)
        }
        return slots
    }

    /// Bootstrap only a reserved, unused namespace. On interruption the
    /// same reservation is retried. Never initialize a committed slot.
    private func finish(_ slot: LinkSlot, after slots: [LinkSlot]) throws {
        guard let assistant = slot.assistant, case .absent = keyStore(slot.account).load() else { throw Failure.inconsistentSlot }
        let folder = directory(slot)
        _ = try exists(folder, folder: true)
        try DurableFile.prepareDirectory(folder)
        try DurableFile.flushDirectory(root)
        _ = try exists(vault(slot), folder: true)
        try DurableFile.prepareDirectory(vault(slot))
        let marker = vault(slot).appendingPathComponent("slot")
        try DurableFile.removeAbandoned(beside: marker)
        let entries = try FileManager.default.contentsOfDirectory(atPath: vault(slot).path)
        if entries.isEmpty {
            try DurableFile.write(Array(slot.id.utf8), to: marker)
        } else {
            guard entries == ["slot"], try exists(marker), case .value(let bytes) = DurableFile.read(marker),
                  bytes == Array(slot.id.utf8) else { throw Failure.inconsistentSlot }
        }
        let files = FileLinkStorage(directory: folder)
        try files.removeAbandonedWrites()
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let allowed: Set<String> = ["files", LinkFile.app.rawValue, "chat.sqlite", "chat.sqlite-wal", "chat.sqlite-shm", "chat.sqlite-journal"]
        guard Set(names).isSubset(of: allowed) else { throw Failure.inconsistentSlot }
        for name in names where name != "files" { _ = try exists(folder.appendingPathComponent(name)) }
        // Materialize the engine's own empty document before publication.
        // A missing file later cannot masquerade as an unused slot.
        var link = PhoneLink(device: assistant, storage: files)
        link.start()
        guard link.currentPhase == .unpaired, link.assistant == nil, !link.mustErase, link.unanswered == 0 else {
            throw Failure.inconsistentSlot
        }
        if case .absent = files.load(.app) {
            guard !link.forget(now: LinkTime(milliseconds: 0)).isEmpty else { throw Failure.unavailable }
        }
        let chat = SQLiteChatStore(url: folder.appendingPathComponent("chat.sqlite"), slot: slot, preparing: true)
        guard case .value(let known) = chat.known(), known.isEmpty,
              case .value(let rows) = chat.rows(of: assistant.hex), rows.isEmpty else { throw Failure.inconsistentSlot }
        try DurableFile.flushDirectory(folder)
        try persist(slots + [slot])
    }
}
