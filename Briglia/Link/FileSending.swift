import BrigliaLink
import Foundation

// Files the user sends (the app's fifth slice; the CLI's stage S10, plan §6,
// the phone's side): sealed with a fresh key, uploaded to the first two
// hosts that accept it (each upload authorized by a key made for it alone,
// recorded before the upload so the upload can be deleted later), or sent
// through the relays when no host takes it and it is at most 256 KB, or
// refused with words (a larger file can't wait for a connection). The
// computer fetches it, checks it and keeps it before it answers; the uploads
// are deleted once it has (or after 72 hours).

/// One file the user chose to send.
struct OutgoingFile: Sendable, Equatable {
    /// The interface's id for it (the composer's).
    var id = UUID()
    var bytes: [UInt8]
    var name: String
    var mime: String
    var fileClass: LinkEnvelope.FileClass
    /// "WxH" for a photo, when known.
    var dimensions: String?
    /// (Media slice) the original of a compressed photo or video, sent
    /// instead when the message goes with "Full quality" on; nil: one copy
    /// only. A draft's only: `resolved` drops it, so the host never sees it.
    var original: Original? = nil
    /// (Build 3) a video's tray thumbnail: the phone's own. A draft's only:
    /// `resolved` drops it, so the host never sees it (nothing new goes over
    /// the link).
    var poster: Data? = nil

    /// (Media slice) see `original`.
    enum Original: Sendable, Equatable {
        /// The original (at most 50 MB).
        case copy(bytes: [UInt8], name: String, mime: String, dimensions: String?)
        /// The original is larger than 50 MB (its size): only the
        /// compressed copy can go.
        case tooLarge(Int)
    }

    /// (Media slice) the copy that leaves, for the message's switch. With
    /// "Full quality" on: the original when there is one; an original over
    /// 50 MB is refused (nil) unless `compressTooLarge` (the user said
    /// "Send compressed"), and then the compressed copy goes.
    func resolved(fullQuality: Bool, compressTooLarge: Bool = false) -> OutgoingFile? {
        var chosen = self
        chosen.original = nil
        chosen.poster = nil
        guard fullQuality, let original else { return chosen }
        switch original {
        case .copy(let bytes, let name, let mime, let dimensions):
            // (Codex round 1, R1) an original over the transport's limit is
            // "too large at full quality" whatever its preparation said: the
            // draft is kept and the compressed copy offered, never emptied and
            // refused.
            guard bytes.count <= BlossomClient.maximumFileBytes else { return compressTooLarge ? chosen : nil }
            chosen.bytes = bytes
            chosen.name = name
            chosen.mime = mime
            chosen.dimensions = dimensions
            return chosen
        case .tooLarge:
            return compressTooLarge ? chosen : nil
        }
    }
}

/// Every upload this phone made and has not deleted: the host, the stored
/// bytes' hash, the key that authorized it, and the item it belongs to.
struct UploadRecord: Codable, Equatable, Sendable {
    var itemID: String
    var sha256: String
    var host: String
    /// The upload's own key (32 bytes, hex): it signs the deletion.
    var keyHex: String
    /// When it was recorded (milliseconds).
    var at: Int64
    /// The host accepted it (false: recorded, then tried; it may or may not
    /// be there, so it is deleted all the same).
    var accepted = false
    /// (Round 2, RR3) the PUT got a definite answer: accepted (2xx) or
    /// refused (4xx), or it never left (an address refused before sending).
    /// Nil or false: the outcome is not known (a timeout, a lost connection,
    /// a 5xx): the host may still commit it, so a "not there" proves nothing
    /// and the record stays until the sweep. Records of older builds decode
    /// with nil: not known.
    var definite: Bool?
    /// (Round 2, RR3) DELETEs tried for an upload whose outcome is not known,
    /// and when the next one is due (milliseconds): a backoff, so a blob that
    /// lands late is removed long before the sweep.
    var deleteAttempts: Int?
    var nextDeleteAt: Int64?
    /// (Round 3, R3-1) the sweep's final DELETE was sent. The sweep sends it
    /// once, whatever deadline an earlier attempt left; if it fails, every
    /// later DELETE waits for its deadline like any other retry. Nil on
    /// records of older builds: not sent yet.
    var finalAttempted: Bool?
    /// (Round 4, R4-1) the record's revision: every change after it was
    /// added (accepted, definite, a DELETE's outcome) is the next one. Nil on
    /// records of older builds: 0. A write decided from an older state never
    /// replaces a newer one (`supersedes`, `mayRemove`), whatever order the
    /// writes arrive in.
    var revision: Int?

    /// Whether a "not there" from the host settles this record.
    var settledByAbsence: Bool { accepted || definite == true }

    /// The next revision of this record.
    func revised() -> UploadRecord {
        var next = self
        next.revision = (revision ?? 0) + 1
        return next
    }

    /// (Round 4, R4-1) whether this state may replace `stored`: the same
    /// upload (its key) and a later revision.
    func supersedes(_ stored: UploadRecord) -> Bool {
        keyHex == stored.keyHex && (revision ?? 0) > (stored.revision ?? 0)
    }

    /// (Round 4, R4-1) whether a removal decided from this state may remove
    /// `stored`: the same upload, and nothing newer saved since.
    func mayRemove(_ stored: UploadRecord) -> Bool {
        keyHex == stored.keyHex && (stored.revision ?? 0) <= (revision ?? 0)
    }
}

/// Where the upload records are kept. Every write is durable when it
/// returns, or it throws.
protocol UploadLedger: AnyObject, Sendable {
    func records() throws -> [UploadRecord]
    func add(_ record: UploadRecord) throws
    func markAccepted(sha256: String, host: String) throws
    func remove(sha256: String, host: String) throws
    /// (Round 2, RR3) replaces the record of the same hash and host.
    func update(_ record: UploadRecord) throws
    /// (Round 4, R4-1) replaces the record of the same hash and host only if
    /// `record` supersedes it. (R4-2) The disk ledger writes and flushes
    /// also when nothing changes, so a write that failed at its flush is
    /// made durable by the retry.
    func updateIfNewer(_ record: UploadRecord) throws
    /// (Round 4, R4-1) removes the record of the same hash and host only if
    /// a removal decided from `decidedFrom` may remove it. (R4-2) The disk
    /// ledger writes and flushes also when nothing is removed (a record
    /// already gone from view may not be gone durably).
    func removeIfCurrent(_ decidedFrom: UploadRecord) throws
}

final class MemoryUploadLedger: UploadLedger, @unchecked Sendable {
    private let lock = NSLock()
    private var held: [UploadRecord] = []
    func records() throws -> [UploadRecord] { lock.withLock { held } }
    func add(_ record: UploadRecord) throws { lock.withLock { held.append(record) } }
    func markAccepted(sha256: String, host: String) throws {
        lock.withLock {
            for i in held.indices where held[i].sha256 == sha256 && held[i].host == host {
                held[i].accepted = true
                held[i] = held[i].revised()
            }
        }
    }
    func remove(sha256: String, host: String) throws {
        lock.withLock { held.removeAll { $0.sha256 == sha256 && $0.host == host } }
    }
    func update(_ record: UploadRecord) throws {
        lock.withLock { for i in held.indices where held[i].sha256 == record.sha256 && held[i].host == record.host { held[i] = record } }
    }
    func updateIfNewer(_ record: UploadRecord) throws {
        lock.withLock {
            for i in held.indices where held[i].sha256 == record.sha256 && held[i].host == record.host && record.supersedes(held[i]) {
                held[i] = record
            }
        }
    }
    func removeIfCurrent(_ decidedFrom: UploadRecord) throws {
        lock.withLock { held.removeAll { $0.sha256 == decidedFrom.sha256 && $0.host == decidedFrom.host && decidedFrom.mayRemove($0) } }
    }
}

/// The ledger in the app's container: one JSON file, written whole and
/// durably (`DurableFile.write`: flushed, renamed, its folder flushed),
/// owner-only, readable after the first unlock, and **never in a backup**
/// (it holds each upload's private deletion key): its folder is kept out
/// of backups, and the file too. (Round 1, R5.) An add that throws was not
/// made durable: the upload it was for is not tried (`FileUpload.upload`).
final class DiskUploadLedger: UploadLedger, @unchecked Sendable {
    let url: URL
    private let lock = NSLock()
    /// The folder's flush (the tests make it fail).
    var flush: (URL) throws -> Void = DurableFile.flushDirectory

    init(url: URL) { self.url = url }

    static func appDefault() -> DiskUploadLedger {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return DiskUploadLedger(url: base.appendingPathComponent("files", isDirectory: true).appendingPathComponent("uploads.json"))
    }

    private func read() throws -> [UploadRecord] {
        switch DurableFile.read(url) {
        case .absent: return []
        case .unreadable: throw CocoaError(.fileReadUnknown)
        case .value(let bytes): return try JSONDecoder().decode([UploadRecord].self, from: Data(bytes))
        }
    }

    private func write(_ records: [UploadRecord]) throws {
        try DurableFile.prepareDirectory(url.deletingLastPathComponent())
        // A write that failed at its flush (or was cut) is made durable, and
        // its copy removed, before this one.
        try DurableFile.removeAbandoned(beside: url, flush: flush)
        try DurableFile.write(Array(try JSONEncoder().encode(records)), to: url, flushDirectory: flush)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var file = url
        try file.setResourceValues(values)
    }

    func records() throws -> [UploadRecord] { try lock.withLock { try read() } }
    func add(_ record: UploadRecord) throws { try lock.withLock { try write(try read() + [record]) } }
    func markAccepted(sha256: String, host: String) throws {
        try lock.withLock {
            var all = try read()
            for i in all.indices where all[i].sha256 == sha256 && all[i].host == host {
                all[i].accepted = true
                all[i] = all[i].revised()
            }
            try write(all)
        }
    }
    func remove(sha256: String, host: String) throws {
        try lock.withLock { try write(try read().filter { !($0.sha256 == sha256 && $0.host == host) }) }
    }
    func update(_ record: UploadRecord) throws {
        try lock.withLock {
            try write(try read().map { $0.sha256 == record.sha256 && $0.host == record.host ? record : $0 })
        }
    }
    func updateIfNewer(_ record: UploadRecord) throws {
        try lock.withLock {
            try write(try read().map { $0.sha256 == record.sha256 && $0.host == record.host && record.supersedes($0) ? record : $0 })
        }
    }
    func removeIfCurrent(_ decidedFrom: UploadRecord) throws {
        try lock.withLock {
            try write(try read().filter { !($0.sha256 == decidedFrom.sha256 && $0.host == decidedFrom.host && decidedFrom.mayRemove($0)) })
        }
    }
}

/// How one sealed file leaves the phone.
enum FileUpload {
    enum Way: Equatable, Sendable {
        /// The URLs of the hosts that accepted it (one or two).
        case hosts([String])
        /// No host took it, and it is small enough for the relays.
        case inline
        /// No host took it, and it is too large for the relays.
        case refused
        /// Too large for the relays, and not every host could be asked: the
        /// connection dropped, or a host didn't answer.
        case unreached
    }

    /// Uploads to the first two hosts that accept it, recording each upload
    /// (with its own key) before it is tried.
    static func upload(
        _ sealed: BlobCipher.Sealed, itemID: String, hosts: [String], blossom: BlossomClient, ledger: any UploadLedger,
        now: @Sendable () -> Int64
    ) async -> Way {
        var accepted: [String] = []
        var unasked = false, tooLarge = false
        for host in hosts where accepted.count < 2 {
            var entropy = SystemEntropy()
            let keyBytes = entropy.nextBytes(32)
            guard let key = try? LinkSecretKey(bytes: keyBytes) else { continue }
            // Recorded before it is tried: an upload that went through and
            // whose answer was lost is deleted all the same.
            do {
                try ledger.add(UploadRecord(itemID: itemID, sha256: sealed.storedSHA256, host: host, keyHex: LinkHex.encode(keyBytes), at: now()))
            } catch {
                unasked = true
                continue
            }
            switch await blossom.upload(sealed.stored, sha256Hex: sealed.storedSHA256, to: host, secret: key, now: now() / 1000) {
            case .success(let url):
                try? ledger.markAccepted(sha256: sealed.storedSHA256, host: host)
                accepted.append(url)
            case .failure(let failure):
                if failure == .unreachable { unasked = true }
                if failure == .refused(status: 413) { tooLarge = true }
                // (Round 2, RR3) only a definite answer settles the record; a
                // timeout or a lost connection leaves the outcome not known.
                if failure.isDefinite, var record = try? ledger.records().first(where: { $0.sha256 == sealed.storedSHA256 && $0.host == host }) {
                    record.definite = true
                    try? ledger.updateIfNewer(record.revised())
                }
                continue
            }
        }
        if !accepted.isEmpty { return .hosts(accepted) }
        if sealed.stored.count <= BlossomClient.maximumInlineBytes { return .inline }
        return unasked && !tooLarge ? .unreached : .refused
    }

    /// Deletes the uploads of one stored file. A record goes when its host
    /// deleted the blob; when the host says it is not there, only if that
    /// settles it (the PUT's outcome was definite, `settledByAbsence`) or if
    /// it is the sweep's final DELETE. (Round 2, RR3) Otherwise, and when the
    /// DELETE failed, the record stays and its next DELETE is due after the
    /// backoff (`retrySteps`, one step longer per attempt, the last for ever).
    /// (Round 3, R3-1) what one DELETE needs written to the ledger.
    /// (Round 4, R4-1) each write carries the state it was decided from (a
    /// removal) or its new revision (an update), and is applied only if
    /// nothing newer was saved since, in whatever order it arrives.
    enum LedgerWrite: Sendable, Equatable {
        case remove(UploadRecord)
        case update(UploadRecord)

        func apply(to ledger: any UploadLedger) throws {
            switch self {
            case .remove(let decidedFrom): try ledger.removeIfCurrent(decidedFrom)
            case .update(let record): try ledger.updateIfNewer(record)
            }
        }
    }

    /// (Round 3, R3-1) one record's DELETE: the write it needed and whether
    /// the ledger took it. The host keeps a write that failed (its record's
    /// newest state, deadline included) and reads it instead of the stored
    /// record, so a failed write does not turn into a DELETE at every tick;
    /// it lasts for the run.
    struct DeleteOutcome: Sendable, Equatable {
        var key: String
        var write: LedgerWrite
        var saved: Bool
    }

    static func key(_ record: UploadRecord) -> String { record.sha256 + record.host }

    static func delete(
        _ records: [UploadRecord], blossom: BlossomClient, ledger: any UploadLedger, now: Int64, retrySteps: [Int64]
    ) async -> [DeleteOutcome] {
        var outcomes: [DeleteOutcome] = []
        for record in records {
            let write: LedgerWrite
            if let key = try? LinkSecretKey(hex: record.keyHex) {
                let final = now - record.at >= sweepMilliseconds
                let result = await blossom.delete(sha256Hex: record.sha256, at: record.host, secret: key, now: now / 1000)
                switch result {
                case .deleted:
                    write = .remove(record)
                case .notThere where record.settledByAbsence || final:
                    write = .remove(record)
                case .notThere, .failed:
                    var next = record.revised()
                    let attempts = (record.deleteAttempts ?? 0) + 1
                    next.deleteAttempts = attempts
                    let steps = retrySteps.isEmpty ? [60_000] : retrySteps
                    next.nextDeleteAt = now + steps[min(attempts - 1, steps.count - 1)]
                    if final { next.finalAttempted = true }
                    write = .update(next)
                }
            } else {
                write = .remove(record)
            }
            let saved = (try? write.apply(to: ledger)) != nil
            outcomes.append(DeleteOutcome(key: Self.key(record), write: write, saved: saved))
        }
        return outcomes
    }

    /// An upload is deleted after this long even while the computer has not
    /// acknowledged its file (S10's sweep).
    static let sweepMilliseconds: Int64 = 72 * 3_600 * 1_000
}
