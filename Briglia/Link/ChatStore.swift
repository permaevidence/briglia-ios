import Foundation
import SQLite3

/// Which chat something belongs to: a row, a text held by the interface, a
/// piece of work asked of the host.
///
/// Three things, each recorded durably by the app before anything depends on
/// it: the assistant's key and the wipe generation the phone has applied (in
/// the link's file, written by BrigliaLink), and the pairing, which is the
/// device key made for it (in the Keychain: a key is one pairing, and
/// `PhoneHost.pair` saves a new one before the request leaves). A wipe on
/// the computer raises the generation; forgetting ends the pairing; a new
/// pairing has a new device key. So a scope that is equal to the one a text
/// was typed in means: the same chat, and nothing erased since.
struct ChatScope: Equatable, Hashable, Sendable {
    /// The assistant's key (hex).
    var assistant: String
    /// The pairing incarnation: the device key made for it (hex).
    var device: String
    /// The wipe epoch: the assistant's wipe generation the phone has applied.
    var wipe: Int64
}

/// What the phone keeps of a chat, and for how long (owner, 2026-11-16):
///
/// - a new phone starts with an empty chat; nothing older is ever sent to it;
/// - the same phone paired again with the **same** assistant identity (the
///   assistant's key) keeps the chat it saved and continues below it;
/// - another assistant identity starts an empty chat; the chats are never
///   mixed, and going back to an earlier assistant shows its chat again;
/// - a removal on the computer leaves the chat readable; "remove and erase"
///   (and a wipe) erase it: the link says so with `.erase`, and only then;
/// - the user can always delete a chat on the phone;
/// - a text that was not sent when a pairing ended is never sent by itself
///   into a later pairing.
///
/// So a chat is kept **per assistant identity**, and every row says which
/// pairing it was written in (`ChatScope`): the rows of the pairing of this
/// moment are the live chat (`ChatBook`), every other row of that assistant
/// is its archive (`ChatShelf`): read, never written to by the link, never
/// compared with the link's file of another pairing.
enum Retention {
    /// What "Forget this assistant" on the phone does to the chat. False:
    /// it is a disconnect, the chat stays (and "Delete this chat" is its
    /// own action). **This is the coordinator's reading of the owner's
    /// words, not confirmed by the owner** (2026-11-17). It is decided
    /// here and nowhere else: the host's `forget` and the words of the
    /// confirmation both follow this one value.
    static let forgetErasesChat = false
}

/// An assistant the phone keeps a chat of after a pairing with it ended.
struct KnownChat: Equatable, Sendable {
    /// The assistant's key (hex): its identity.
    var assistant: String
    /// Its name when the pairing ended.
    var name: String
    /// When that was (milliseconds). The most recent one is the chat the
    /// app shows when the phone is paired with nobody.
    var used: Int64
}

/// What the phone still has to erase of an assistant from before a wipe
/// on the computer that it did not see: every row of that assistant of a
/// wipe generation below `before`. Until it is done those rows are never
/// shown.
struct Purge: Equatable, Sendable {
    var assistant: String
    var before: Int64
}

/// One line of the app chat as the phone keeps it.
///
/// The app chat is only what was sent from the app and what the assistant
/// sent to the app (owner decision): a row is either something the user
/// typed here, or an entry of the assistant's numbered stream.
struct ChatRow: Equatable, Sendable {
    enum Direction: String, Sendable {
        /// Typed on this phone.
        case outgoing = "out"
        /// An entry of the assistant's stream (its replies, its own
        /// messages, and copies of what was typed on another phone).
        case incoming = "in"
    }

    /// How far a row has got. What is on the disk is never ahead of what
    /// happened: `queued` is written after the link's file has the item,
    /// and a terminal state (`accepted`, `refused` by the assistant,
    /// `unknown` from the assistant) is written **before** the link's file
    /// lets the item go (`LinkCustody`).
    enum State: String, Sendable {
        /// Outgoing: in the chat, and not known to be in the link's file.
        case draft
        /// Outgoing: in the link's file; the link transmits it until the
        /// assistant answers.
        case queued
        /// Outgoing: the assistant said it took it (every part of it).
        case accepted
        /// Outgoing: the assistant's counter of settled numbers has passed
        /// every part of it, and what the assistant did with it was not
        /// reported to this phone (the answer was missed; the assistant
        /// keeps no outcome behind its counter). It reached the computer:
        /// that is all that is known, and all that is claimed.
        case settled
        /// Outgoing: it will not be sent as it is. `code` says why: one of
        /// the assistant's reasons, or `unsent` (it never was in the link's
        /// file, and may be sent again under the same id).
        case refused
        /// Outgoing: what became of it is not known. It was in the link's
        /// file and is not, and the chat does not say why (`code` nil), or
        /// the assistant itself said it does not know (`uncertain`). Never
        /// sent again except by the user, and then as a new item; it stays
        /// "not known" until the link's file holds that new item.
        case unknown
        /// Outgoing, of a pairing that ended: the user sent it again later,
        /// as a new text in a later pairing (`code` is that text's row id).
        /// It says nothing about what became of this submission.
        case resent
        /// Incoming: stored.
        case shown
    }

    enum Kind: String, Sendable {
        case text
        /// A file description (stage S10 shows it; until then a placeholder).
        case file
        /// A numbered control message (a menu, a result); kept, not shown yet.
        case control
        /// "Some messages were not delivered" (plan §4.4).
        case lost
    }

    /// The row's identity in the interface: a UUID.
    var localID: String
    /// The chat it was written in (its origin incarnation and epoch).
    var scope: ChatScope
    var direction: Direction
    /// Incoming: the entry's number in the assistant's stream.
    var number: Int64?
    /// Outgoing: the id of the link's item. Incoming: the entry's message id.
    var itemID: String
    /// Incoming: `assistant`, `user` (typed on another phone) or `notice`.
    var role: String
    var kind: Kind
    var text: String
    /// The real time inside the message, in milliseconds.
    var sentAt: Int64
    var state: State
    var code: String?

    /// `code` of a row that never was in the link's file.
    static let unsent = "unsent"
    /// `code` of an unknown row the assistant called uncertain.
    static let uncertain = "uncertain"
}

/// A control request can outlive its press. Keep its scoped digest and
/// stream positions, never the command or the reply text.
protocol UpdateRequestStore {
    func reconcileUpdates(_ file: LinkFileProbe.Contents, scope: ChatScope, adding id: String?) throws
    func recordUpdateReply(_ id: String, number: Int64, scope: ChatScope) throws -> Bool
    func isUpdate(_ id: String, scope: ChatScope) throws -> Bool
    func removeUpdatesAfterUnpairing(device: String) throws
}

/// The chat on the phone. Every write is durable when it returns, or it
/// throws; a write that threw may or may not have reached the disk, and the
/// caller treats it as not done.
protocol ChatStore: AnyObject {
    var updateRequests: any UpdateRequestStore { get }
    /// The rows of an assistant's chats (every pairing the store holds),
    /// in the order they were added.
    func rows(of assistant: String) -> Stored<[ChatRow]>
    /// Adds a row. An incoming row whose number is already stored for its
    /// scope, and any row whose `localID` is already stored, changes nothing.
    func add(_ row: ChatRow) throws
    /// Changes the state of the outgoing row with this item id **in this
    /// chat** (a row of another pairing is never touched: it is archive).
    /// Throws when there is no such row: a state that was not written is
    /// never reported as written.
    func setState(_ state: ChatRow.State, code: String?, itemID: String, scope: ChatScope) throws
    /// The row is to be submitted as a new item: another item id. Its
    /// state stays as it is (what became of the submission before is
    /// still not known) until the link's file holds the new item. Throws
    /// when there is no such row in this chat.
    func resubmit(localID: String, itemID: String, scope: ChatScope) throws
    /// (Fifth slice) the code of an incoming row of this chat (a file that
    /// never came: `unreceived-…`). Throws when there is no such row.
    func setIncomingCode(_ code: String?, localID: String, scope: ChatScope) throws
    /// Erases every chat of an assistant (whatever pairing its rows are
    /// of) and forgets the assistant. Erasing what is not there succeeds.
    /// **It touches nothing of any other assistant**, also when it fails:
    /// an erase that could not be done throws, and is asked again.
    func erase(assistant: String) throws
    /// Delete this chat while the pairing continues. Only the markers
    /// needed to recognize outstanding or replayable results survive.
    func eraseChat(continuing scope: ChatScope, file: LinkFileProbe.Contents) throws
    /// Erases what the phone kept of an assistant from before a wipe: its
    /// rows of a wipe generation below `wipe`. The assistant stays known.
    /// What was deleted is also made unreadable in the file (the log is
    /// emptied, the file rewritten): a call that deleted the rows and
    /// could not do that throws, and "nothing left to delete" at the next
    /// call is not "it was done": that is why the duty below is recorded
    /// first and released last.
    func erase(assistant: String, before wipe: Int64) throws

    /// **The phone holds rows of an assistant from before a wipe it did
    /// not see** (it was not paired then): owed from here on, across a
    /// crash and across the end of the pairing that found it, until
    /// `releasePurge`. Recorded only when there are such rows (rows of
    /// that assistant below wipe generation `wipe`); a duty that is there
    /// already for a lower generation is raised. `endPairing` records the
    /// same in its own step, so that a pairing cannot end without it.
    func owePurge(assistant: String, before wipe: Int64) throws
    func purges() -> Stored<[Purge]>
    /// The rows from before generation `wipe` were erased
    /// (`erase(assistant:before:)` returned): the duty is done.
    func releasePurge(assistant: String, before wipe: Int64) throws

    /// The assistants the phone keeps a chat of, the most recent first.
    func known() -> Stored<[KnownChat]>
    /// **A pairing ends and its chat stays.** In one step: the assistant
    /// is remembered (`known`), and every text of that pairing that was
    /// still on its way says what is known about it from now on: `held`
    /// are the item ids the link's file held (they may have reached the
    /// computer: not known); a draft the file did not hold never left
    /// the phone (not sent). Nothing of it is ever sent by itself again.
    func endPairing(_ scope: ChatScope, name: String, held: Set<String>, at: Int64) throws
    /// The user sends a text of an ended pairing again: in one step the
    /// old row says so (`resent`) and `row` (a new row of the chat of
    /// this moment, a draft) is added. Throws, and changes nothing, when
    /// the old row is not one that may be sent again.
    func carry(localID: String, as row: ChatRow) throws

    /// The user asked to delete an assistant's chat on the phone: owed
    /// from here on, across a crash, until `release`.
    func owe(assistant: String) throws
    func owed() -> Stored<[String]>
    /// The chat was erased and nothing of it is left beside the store.
    func release(assistant: String) throws
}

/// The chat in a SQLite database (plan §8): write-ahead log, every commit
/// flushed to the disk before the call returns.
///
/// Text is bound and read with its length in bytes: a text may hold any
/// character the protocol carries, U+0000 included.
///
/// Not done yet, because it needs the company's identifiers: the database
/// in the App Group container, where the notification extension can write.
final class SQLiteChatStore: ChatStore, UpdateRequestStore {
    var updateRequests: any UpdateRequestStore { self }
    /// SQLite said no: `code` is **its** result code, and nothing else is
    /// ever put there.
    struct Failure: Error {
        let step: String
        let code: Int32
    }

    /// The database is of a layout this build does not know (an older or
    /// a newer build's). It is a database, and what it holds may be every
    /// assistant's chat: it cannot be read by this build, and **nothing in
    /// it is ever removed by this build**, whatever its number is. (It is
    /// an error of its own: as a `Failure` its number would be taken for
    /// one of SQLite's, and layout 26 for "this is not a database".)
    struct UnknownLayout: Error {
        let layout: Int64
    }

    /// The layout of the database. Layout 2 (the first wiring slice: the
    /// rows, one pairing's chat at a time) and layout 3 (the chats the
    /// phone keeps) are brought to layout 4 when they are opened: the rows
    /// stay as they are, every assistant that has rows becomes a known
    /// chat (from 2), the table of purges that are owed is added, and
    /// nothing is sent because of it (a row of a pairing that is not the
    /// one of this moment is archive, whatever its state says). Any other
    /// layout is "cannot be read", and is left as it is.
    static let layout: Int64 = 4

    private let url: URL
    private var database: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private let clock: any LinkClock
    private enum UpdateError: Error { case wrongScope, allProtected }
    private static let updateLimit = 256
    private static let updateLifetime: Int64 = 14 * 86_400_000

    init(url: URL, clock: any LinkClock = SystemLinkClock()) {
        self.url = url
        self.clock = clock
    }

    deinit {
        close()
    }

    private func close() {
        if let database { sqlite3_close_v2(database) }
        database = nil
    }

    private func opened() throws -> OpaquePointer {
        if let database { return database }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let code = handle.map { sqlite3_errcode($0) } ?? SQLITE_CANTOPEN
            if let handle { sqlite3_close_v2(handle) }
            throw Failure(step: "open", code: code)
        }
        do {
            // Durable commits: the log is flushed on every commit, and
            // flushed to the disk itself (F_FULLFSYNC), not to its cache.
            for pragma in ["PRAGMA journal_mode=WAL", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON", "PRAGMA checkpoint_fullfsync=ON"] {
                try execute(pragma, on: handle)
            }
            let tables = try whole("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'rows'", on: handle)
            let layout = try whole("PRAGMA user_version", on: handle)
            if tables == 0 {
                try execute("BEGIN IMMEDIATE", on: handle)
                try execute("""
                    CREATE TABLE rows (
                        position INTEGER PRIMARY KEY AUTOINCREMENT,
                        assistant TEXT NOT NULL,
                        device TEXT NOT NULL,
                        wipe INTEGER NOT NULL,
                        local_id TEXT NOT NULL UNIQUE,
                        direction TEXT NOT NULL,
                        number INTEGER,
                        item_id TEXT NOT NULL,
                        role TEXT NOT NULL,
                        kind TEXT NOT NULL,
                        body TEXT NOT NULL,
                        sent_at INTEGER NOT NULL,
                        state TEXT NOT NULL,
                        code TEXT
                    )
                    """, on: handle)
                // An entry's number is its own within one stream: the
                // assistant's, in one pairing, in one wipe generation.
                try execute("CREATE UNIQUE INDEX rows_incoming ON rows (assistant, device, wipe, number) WHERE number IS NOT NULL", on: handle)
                try execute("CREATE INDEX rows_item ON rows (assistant, item_id)", on: handle)
                try createRegistry(on: handle)
                try createPurges(on: handle)
                try execute("PRAGMA user_version = \(SQLiteChatStore.layout)", on: handle)
                try execute("COMMIT", on: handle)
            } else if layout == 2 || layout == 3 {
                try execute("BEGIN IMMEDIATE", on: handle)
                if layout == 2 {
                    try createRegistry(on: handle)
                    try execute("INSERT OR IGNORE INTO chats (assistant, name, used) SELECT assistant, '', max(sent_at) FROM rows GROUP BY assistant", on: handle)
                }
                try createPurges(on: handle)
                try execute("PRAGMA user_version = \(SQLiteChatStore.layout)", on: handle)
                try execute("COMMIT", on: handle)
            } else if layout != SQLiteChatStore.layout {
                throw UnknownLayout(layout: layout)
            }
            try openUpdates(on: handle)
        } catch {
            sqlite3_close_v2(handle)
            throw error
        }
        database = handle
        return handle
    }

    /// Opening SQLite can precede reading the pairing key. Leave the import
    /// pending until the host can supply the validated link file and scope.
    private func openUpdates(on handle: OpaquePointer) throws {
        if try whole("SELECT count(*) FROM pragma_table_info('update_requests') WHERE name = 'assistant'", on: handle) == 0 {
            try execute("BEGIN IMMEDIATE", on: handle)
            // Preserve the digest-only table from the earlier build-7 draft.
            try execute("CREATE TABLE IF NOT EXISTS update_requests (digest TEXT PRIMARY KEY) WITHOUT ROWID", on: handle)
            try execute("ALTER TABLE update_requests RENAME TO update_import", on: handle)
            try execute("""
                CREATE TABLE update_requests (
                    digest TEXT PRIMARY KEY, assistant TEXT NOT NULL, device TEXT NOT NULL, wipe INTEGER NOT NULL,
                    created INTEGER NOT NULL, request INTEGER NOT NULL, reply INTEGER
                )
                """, on: handle)
            try execute("CREATE INDEX update_scope ON update_requests (assistant, device, wipe)", on: handle)
            try execute("COMMIT", on: handle)
        }
        let cutoff = clock.now().milliseconds - Self.updateLifetime
        try execute("DELETE FROM update_requests WHERE reply = 0 AND created < \(cutoff)", on: handle)
    }

    /// The tables beside the rows: the assistants a chat is kept of, and
    /// the chats the user asked to delete and that are not erased yet.
    private func createRegistry(on handle: OpaquePointer) throws {
        try execute("CREATE TABLE chats (assistant TEXT PRIMARY KEY, name TEXT NOT NULL, used INTEGER NOT NULL)", on: handle)
        try execute("CREATE TABLE duties (assistant TEXT PRIMARY KEY)", on: handle)
    }

    /// The purges that are owed (`Purge`): one per assistant.
    private func createPurges(on handle: OpaquePointer) throws {
        try execute("CREATE TABLE purges (assistant TEXT PRIMARY KEY, wipe INTEGER NOT NULL)", on: handle)
    }

    /// Records, in whatever transaction is open, that the rows of an
    /// assistant below a wipe generation are to be erased: only when
    /// there are such rows, and never lowering a duty that is there.
    private func notePurge(assistant: String, before wipe: Int64) throws {
        try perform("""
            INSERT INTO purges (assistant, wipe)
            SELECT ?1, ?2 WHERE EXISTS (SELECT 1 FROM rows WHERE assistant = ?1 AND wipe < ?2)
                OR EXISTS (SELECT 1 FROM update_requests WHERE assistant = ?1 AND wipe < ?2)
            ON CONFLICT (assistant) DO UPDATE SET wipe = excluded.wipe WHERE excluded.wipe > purges.wipe
            """, [.text(assistant), .whole(wipe)], step: "owe purge")
    }

    /// Several statements, all of them or none.
    private func atomically(_ body: () throws -> Void) throws {
        let handle = try opened()
        try execute("BEGIN IMMEDIATE", on: handle)
        do {
            try body()
            try execute("COMMIT", on: handle)
        } catch {
            _ = sqlite3_exec(handle, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func execute(_ sql: String, on handle: OpaquePointer) throws {
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw Failure(step: "exec", code: code) }
    }

    /// The one whole number a statement gives.
    private func whole(_ sql: String, on handle: OpaquePointer) throws -> Int64 {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw Failure(step: "prepare", code: code) }
        defer { sqlite3_finalize(statement) }
        let step = sqlite3_step(statement)
        guard step == SQLITE_ROW else { throw Failure(step: "read", code: step) }
        return sqlite3_column_int64(statement, 0)
    }

    private enum Value {
        case text(String?)
        case whole(Int64?)
    }

    /// A statement with its values bound. Every bind is checked: a value
    /// that was not bound would be stored as something else.
    private func prepared(_ sql: String, _ values: [Value]) throws -> OpaquePointer {
        let handle = try opened()
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw Failure(step: "prepare", code: code) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let bound: Int32
            switch value {
            case .text(let text?):
                // The length in bytes, said outright: a length of -1 would
                // end the text at its first U+0000.
                var bytes = Array(text.utf8)
                let count = bytes.count
                guard count <= Int(Int32.max) else {
                    sqlite3_finalize(statement)
                    throw Failure(step: "bind", code: SQLITE_TOOBIG)
                }
                // An empty text still needs a pointer: a nil one binds NULL.
                if bytes.isEmpty { bytes.append(0) }
                bound = bytes.withUnsafeBufferPointer { buffer in
                    buffer.withMemoryRebound(to: CChar.self) { sqlite3_bind_text(statement, index, $0.baseAddress, Int32(count), SQLiteChatStore.transient) }
                }
            case .whole(let number?):
                bound = sqlite3_bind_int64(statement, index, number)
            case .text(nil), .whole(nil):
                bound = sqlite3_bind_null(statement, index)
            }
            guard bound == SQLITE_OK else {
                sqlite3_finalize(statement)
                throw Failure(step: "bind", code: bound)
            }
        }
        return statement
    }

    /// Runs a statement that returns nothing. Gives the number of rows it changed.
    @discardableResult
    private func perform(_ sql: String, _ values: [Value], step name: String) throws -> Int32 {
        let statement = try prepared(sql, values)
        let code = sqlite3_step(statement)
        sqlite3_finalize(statement)
        guard code == SQLITE_DONE else { throw Failure(step: name, code: code) }
        return sqlite3_changes(try opened())
    }

    private func updateDigest(_ id: String, _ scope: ChatScope) -> Value {
        .text(StableID.make("upgrade", scope.assistant, scope.device, String(scope.wipe), id))
    }

    /// A device key belongs to one pairing. The host calls this only
    /// after the link file confirms the end. `endPairing` itself runs
    /// before that save, which can still fail and leave the pairing live.
    func removeUpdatesAfterUnpairing(device: String) throws {
        try perform("DELETE FROM update_requests WHERE device = ? AND assistant IN (SELECT assistant FROM chats)",
                    [.text(device)], step: "end update requests")
    }

    /// The two streams progress independently. A missing request can still
    /// have a reply on its way. A seen reply can still be replayed until
    /// the link file's cumulative position covers it. Only then, and once
    /// the request has left the file, does reply become zero (evictable).
    @discardableResult
    private func settleUpdates(_ file: LinkFileProbe.Contents, scope: ChatScope, now: Int64) throws -> Int64 {
        guard file.paired, file.assistant == scope.assistant, file.generation == scope.wipe,
              let next = file.nextNumber else { throw UpdateError.wrongScope }
        let chat: [Value] = [.text(scope.assistant), .text(scope.device), .whole(scope.wipe)]
        let handle = try opened()
        if try whole("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = 'update_import'", on: handle) != 0 {
            for item in file.updates {
                try perform("""
                    INSERT OR IGNORE INTO update_requests (assistant, device, wipe, digest, created, request)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """, chat + [updateDigest(item.id, scope), .whole(item.at), .whole(item.number)], step: "import update")
            }
            // Only the live pairing can still receive replies. An old
            // digest already binds the full scope and cannot match another.
            try perform("""
                INSERT OR IGNORE INTO update_requests (assistant, device, wipe, digest, created, request)
                SELECT ?, ?, ?, digest, ?, 0 FROM update_import
                """, chat + [.whole(now)], step: "import digests")
            try execute("DROP TABLE update_import", on: handle)
        }
        // A reservation whose number was never consumed could not
        // have left the phone (including a crash before enqueue).
        let here = "assistant = ? AND device = ? AND wipe = ?"
        try perform("DELETE FROM update_requests WHERE \(here) AND request >= ?",
                    chat + [.whole(next)], step: "discard unsent update")
        let held = file.items.map { String($0.number) }.joined(separator: ",")
        let released = held.isEmpty ? "" : " AND request NOT IN (\(held))"
        try perform("UPDATE update_requests SET reply = 0 WHERE \(here) AND reply BETWEEN 1 AND ?\(released)",
                    chat + [.whole(file.have)], step: "acknowledge updates")
        return next
    }

    func reconcileUpdates(_ file: LinkFileProbe.Contents, scope: ChatScope, adding id: String?) throws {
        let chat: [Value] = [.text(scope.assistant), .text(scope.device), .whole(scope.wipe)]
        let here = "assistant = ? AND device = ? AND wipe = ?"
        let now = clock.now().milliseconds
        try atomically {
            let next = try settleUpdates(file, scope: scope, now: now)
            if let id {
                try perform("""
                    INSERT INTO update_requests (assistant, device, wipe, digest, created, request)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """, chat + [updateDigest(id, scope), .whole(now), .whole(next)], step: "remember update")
            }
            // Protected entries count towards the limit. Evict the oldest
            // settled entries first, including ties on the same clock tick.
            try perform("DELETE FROM update_requests WHERE reply = 0 AND created < ?",
                        [.whole(now - Self.updateLifetime)], step: "expire updates")
            try perform("""
                DELETE FROM update_requests WHERE reply = 0 AND rowid IN (
                    SELECT rowid FROM update_requests WHERE \(here)
                    ORDER BY (reply IS 0), created DESC, request DESC LIMIT -1 OFFSET \(Self.updateLimit)
                )
                """, chat, step: "prune updates")
            if id != nil {
                // With no safe eviction, roll back the reservation before
                // transmission. A later tap can try again after a receipt.
                let check = try prepared("SELECT 1 FROM update_requests WHERE \(here) LIMIT 1 OFFSET \(Self.updateLimit)", chat)
                defer { sqlite3_finalize(check) }
                let code = sqlite3_step(check)
                if code == SQLITE_ROW { throw UpdateError.allProtected }
                guard code == SQLITE_DONE else { throw Failure(step: "update capacity", code: code) }
            }
        }
    }

    func recordUpdateReply(_ id: String, number: Int64, scope: ChatScope) throws -> Bool {
        guard try isUpdate(id, scope: scope) else { return false }
        guard try perform("UPDATE update_requests SET reply = ? WHERE digest = ?",
                          [.whole(number), updateDigest(id, scope)], step: "record update reply") == 1 else {
            throw Failure(step: "record update reply", code: SQLITE_NOTFOUND)
        }
        return true
    }

    func isUpdate(_ id: String, scope: ChatScope) throws -> Bool {
        let statement = try prepared("""
            SELECT 1 FROM update_requests WHERE digest = ? AND (reply IS NOT 0 OR created >= ?)
            """, [updateDigest(id, scope), .whole(clock.now().milliseconds - Self.updateLifetime)])
        defer { sqlite3_finalize(statement) }
        let code = sqlite3_step(statement)
        switch code {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw Failure(step: "read update", code: code)
        }
    }

    func rows(of assistant: String) -> Stored<[ChatRow]> {
        guard let statement = try? prepared("""
            SELECT local_id, direction, number, item_id, role, kind, body, sent_at, state, code, device, wipe
            FROM rows WHERE assistant = ? ORDER BY position
            """, [.text(assistant)]) else { return .unreadable }
        defer { sqlite3_finalize(statement) }
        var rows: [ChatRow] = []
        func text(_ column: Int32) -> String? { SQLiteChatStore.text(statement, column) }
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW, let localID = text(0), let direction = text(1).flatMap(ChatRow.Direction.init(rawValue:)),
                  let itemID = text(3), let role = text(4), let kind = text(5).flatMap(ChatRow.Kind.init(rawValue:)),
                  let body = text(6), let state = text(8).flatMap(ChatRow.State.init(rawValue:)), let device = text(10) else { return .unreadable }
            let number: Int64? = sqlite3_column_type(statement, 2) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, 2)
            rows.append(ChatRow(
                localID: localID, scope: ChatScope(assistant: assistant, device: device, wipe: sqlite3_column_int64(statement, 11)),
                direction: direction, number: number, itemID: itemID, role: role, kind: kind, text: body,
                sentAt: sqlite3_column_int64(statement, 7), state: state, code: text(9)))
        }
        return .value(rows)
    }

    func add(_ row: ChatRow) throws {
        try insert(row)
    }

    /// Gives 1 when the row was added, 0 when it was there already.
    @discardableResult
    private func insert(_ row: ChatRow) throws -> Int32 {
        try perform("""
            INSERT OR IGNORE INTO rows (assistant, device, wipe, local_id, direction, number, item_id, role, kind, body, sent_at, state, code)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [
                .text(row.scope.assistant), .text(row.scope.device), .whole(row.scope.wipe), .text(row.localID), .text(row.direction.rawValue),
                .whole(row.number), .text(row.itemID), .text(row.role), .text(row.kind.rawValue), .text(row.text), .whole(row.sentAt),
                .text(row.state.rawValue), .text(row.code),
            ], step: "insert")
    }

    func setState(_ state: ChatRow.State, code: String?, itemID: String, scope: ChatScope) throws {
        let changed = try perform(
            "UPDATE rows SET state = ?, code = ? WHERE assistant = ? AND device = ? AND wipe = ? AND item_id = ? AND direction = 'out'",
            [.text(state.rawValue), .text(code), .text(scope.assistant), .text(scope.device), .whole(scope.wipe), .text(itemID)], step: "update")
        guard changed >= 1 else { throw Failure(step: "update", code: SQLITE_NOTFOUND) }
    }

    func setIncomingCode(_ code: String?, localID: String, scope: ChatScope) throws {
        let changed = try perform(
            "UPDATE rows SET code = ? WHERE assistant = ? AND device = ? AND wipe = ? AND local_id = ? AND direction = 'in'",
            [.text(code), .text(scope.assistant), .text(scope.device), .whole(scope.wipe), .text(localID)], step: "update")
        guard changed >= 1 else { throw Failure(step: "update", code: SQLITE_NOTFOUND) }
    }

    func resubmit(localID: String, itemID: String, scope: ChatScope) throws {
        let changed = try perform(
            "UPDATE rows SET item_id = ?, code = NULL WHERE assistant = ? AND device = ? AND wipe = ? AND local_id = ? AND direction = 'out'",
            [.text(itemID), .text(scope.assistant), .text(scope.device), .whole(scope.wipe), .text(localID)], step: "update")
        guard changed >= 1 else { throw Failure(step: "update", code: SQLITE_NOTFOUND) }
    }

    func known() -> Stored<[KnownChat]> {
        guard let statement = try? prepared("SELECT assistant, name, used FROM chats ORDER BY used DESC, assistant", []) else { return .unreadable }
        defer { sqlite3_finalize(statement) }
        var chats: [KnownChat] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW, let assistant = SQLiteChatStore.text(statement, 0), let name = SQLiteChatStore.text(statement, 1) else {
                return .unreadable
            }
            chats.append(KnownChat(assistant: assistant, name: name, used: sqlite3_column_int64(statement, 2)))
        }
        return .value(chats)
    }

    func endPairing(_ scope: ChatScope, name: String, held: Set<String>, at: Int64) throws {
        let ids = held.sorted()
        let marks = ids.isEmpty ? "''" : ids.map { _ in "?" }.joined(separator: ", ")
        let chat: [Value] = [.text(scope.assistant), .text(scope.device), .whole(scope.wipe)]
        let items = ids.map { Value.text($0) }
        try atomically {
            // What the link's file held may have reached the computer: not
            // known, whatever the row said (a draft or "not sent" whose
            // change was not saved, a text on its way). A text marked as
            // on its way that the file did not hold: not known either.
            try perform("""
                UPDATE rows SET state = 'unknown', code = NULL
                WHERE assistant = ? AND device = ? AND wipe = ? AND direction = 'out' AND (
                    (item_id IN (\(marks)) AND (state IN ('draft', 'queued') OR (state = 'refused' AND code = 'unsent')))
                    OR (item_id NOT IN (\(marks)) AND state = 'queued'))
                """, chat + items + items, step: "end pairing")
            // A draft the file did not hold never was in it: it never left.
            try perform("""
                UPDATE rows SET state = 'refused', code = 'unsent'
                WHERE assistant = ? AND device = ? AND wipe = ? AND direction = 'out' AND state = 'draft'
                """, chat, step: "end pairing")
            try perform(
                "INSERT INTO chats (assistant, name, used) VALUES (?, ?, ?) ON CONFLICT (assistant) DO UPDATE SET name = excluded.name, used = excluded.used",
                [.text(scope.assistant), .text(name), .whole(at)], step: "remember")
            // The link's file forgets the wipe generation with the pairing.
            // If the phone still holds rows of this assistant from before
            // that generation (a wipe it did not see, not erased yet), the
            // duty to erase them is recorded in this very step: a pairing
            // cannot end and take that knowledge with it.
            try notePurge(assistant: scope.assistant, before: scope.wipe)
        }
    }

    func carry(localID: String, as row: ChatRow) throws {
        try atomically {
            // Only a text of this assistant that is archive and was not
            // answered: not sent, or not known what became of it.
            let changed = try perform("""
                UPDATE rows SET state = 'resent', code = ?
                WHERE assistant = ? AND local_id = ? AND direction = 'out' AND NOT (device = ? AND wipe = ?)
                    AND (state IN ('draft', 'queued', 'unknown') OR (state = 'refused' AND code = 'unsent'))
                """, [.text(row.localID), .text(row.scope.assistant), .text(localID), .text(row.scope.device), .whole(row.scope.wipe)], step: "carry")
            guard changed == 1 else { throw Failure(step: "carry", code: SQLITE_NOTFOUND) }
            guard try insert(row) == 1 else { throw Failure(step: "carry", code: SQLITE_CONSTRAINT) }
        }
    }

    func owe(assistant: String) throws {
        try perform("INSERT OR IGNORE INTO duties (assistant) VALUES (?)", [.text(assistant)], step: "owe")
    }

    func owed() -> Stored<[String]> {
        guard let statement = try? prepared("SELECT assistant FROM duties ORDER BY assistant", []) else { return .unreadable }
        defer { sqlite3_finalize(statement) }
        var assistants: [String] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW, let assistant = SQLiteChatStore.text(statement, 0) else { return .unreadable }
            assistants.append(assistant)
        }
        return .value(assistants)
    }

    func release(assistant: String) throws {
        try perform("DELETE FROM duties WHERE assistant = ?", [.text(assistant)], step: "release")
    }

    func owePurge(assistant: String, before wipe: Int64) throws {
        try notePurge(assistant: assistant, before: wipe)
    }

    func purges() -> Stored<[Purge]> {
        guard let statement = try? prepared("SELECT assistant, wipe FROM purges ORDER BY assistant", []) else { return .unreadable }
        defer { sqlite3_finalize(statement) }
        var purges: [Purge] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW, let assistant = SQLiteChatStore.text(statement, 0) else { return .unreadable }
            purges.append(Purge(assistant: assistant, before: sqlite3_column_int64(statement, 1)))
        }
        return .value(purges)
    }

    func releasePurge(assistant: String, before wipe: Int64) throws {
        try perform("DELETE FROM purges WHERE assistant = ? AND wipe <= ?", [.text(assistant), .whole(wipe)], step: "release purge")
    }

    /// Erases every chat of an assistant: its rows, whatever pairing they
    /// are of, its entry among the known chats, and a purge that was owed
    /// for it (everything of it goes here). (A duty to delete it that the
    /// user's own request recorded stays until `release`.)
    ///
    /// **An erase that cannot be done throws and changes nothing else**:
    /// the caller owes it and asks again (`PhoneHost.serviceErasures`,
    /// `serviceDeletions`). It never removes the database: that would take
    /// the chats of the other assistants with it, for a full disk, a
    /// second connection that reads, a file that cannot be opened at that
    /// moment, a database of a layout this build does not know, or one
    /// that SQLite finds damaged (parts of it may still be read). The one
    /// exception is a file that is **not a database at all** (SQLite's own
    /// answer `SQLITE_NOTADB`: what it holds can be read by no build as
    /// any assistant's chat): that file is removed whole, so that a chat
    /// can be started again.
    func erase(assistant: String) throws {
        try erase(assistant: assistant, continuing: nil)
    }

    func eraseChat(continuing scope: ChatScope, file: LinkFileProbe.Contents) throws {
        try erase(assistant: scope.assistant, continuing: (scope, file))
    }

    private func erase(assistant: String, continuing: (ChatScope, LinkFileProbe.Contents)?) throws {
        guard let handle = try openedOrRemoved() else { return }
        try atomically {
            try perform("DELETE FROM rows WHERE assistant = ?", [.text(assistant)], step: "delete")
            if let (scope, file) = continuing {
                // The last acknowledgement or outgoing receipt can be
                // newer than the last reconciliation. Include both here,
                // even on a retry before the chat has been loaded.
                try settleUpdates(file, scope: scope, now: clock.now().milliseconds)
                try perform("""
                    DELETE FROM update_requests
                    WHERE assistant = ? AND (device != ? OR wipe != ? OR reply = 0)
                    """, [.text(assistant), .text(scope.device), .whole(scope.wipe)], step: "delete")
                // Forget the timestamps too. Protected rows never expire,
                // but once settled these should go at the first pruning.
                try perform("UPDATE update_requests SET created = 0 WHERE assistant = ?", [.text(assistant)], step: "delete")
            } else {
                try perform("DELETE FROM update_requests WHERE assistant = ?", [.text(assistant)], step: "delete")
            }
            try perform("DELETE FROM chats WHERE assistant = ?", [.text(assistant)], step: "delete")
            try perform("DELETE FROM purges WHERE assistant = ?", [.text(assistant)], step: "delete")
        }
        try scrub(handle)
    }

    func erase(assistant: String, before wipe: Int64) throws {
        guard let handle = try openedOrRemoved() else { return }
        try atomically {
            try perform("DELETE FROM rows WHERE assistant = ? AND wipe < ?", [.text(assistant), .whole(wipe)], step: "delete")
            try perform("DELETE FROM update_requests WHERE assistant = ? AND wipe < ?", [.text(assistant), .whole(wipe)], step: "delete")
        }
        try scrub(handle)
    }

    /// The database, for an erase. Nil: the file was not a database, and
    /// was removed (there is nothing left to erase).
    ///
    /// Only SQLite's own "this file is not a database" removes the file.
    /// `UnknownLayout` is another type and passes through here untouched,
    /// whatever its number; `SQLITE_CORRUPT` (a database, damaged) is a
    /// failure like any other: the erase stays owed.
    private func openedOrRemoved() throws -> OpaquePointer? {
        do {
            return try opened()
        } catch let failure as Failure where failure.code == SQLITE_NOTADB {
            close()
            for suffix in ["", "-wal", "-shm"] {
                try DurableFile.remove(URL(fileURLWithPath: url.path + suffix))
            }
            return nil
        }
    }

    /// What was deleted must not stay readable in the log or in free
    /// pages: the log is emptied, the file is written again without its
    /// free pages, the log is emptied again. A log that cannot be emptied
    /// (another connection still reads it) is a failure: the pragma says
    /// so in the row it answers with, not in its result code.
    private func scrub(_ handle: OpaquePointer) throws {
        try checkpoint(handle)
        try execute("VACUUM", on: handle)
        try checkpoint(handle)
    }

    private func checkpoint(_ handle: OpaquePointer) throws {
        guard try whole("PRAGMA wal_checkpoint(TRUNCATE)", on: handle) == 0 else { throw Failure(step: "checkpoint", code: SQLITE_BUSY) }
    }

    /// The text of a column, by its length in bytes (it may hold U+0000).
    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL, let pointer = sqlite3_column_text(statement, column) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, column))
        return String(bytes: UnsafeBufferPointer(start: pointer, count: count), encoding: .utf8)
    }
}

/// What the phone keeps of one assistant beside the chat of the pairing of
/// this moment: the rows of the pairings with it that ended. Read, shown,
/// never written to by the link. `connected`: the phone is paired (or
/// pairing) with this assistant right now, and these rows are shown above
/// the live chat; otherwise they are the whole of what is shown.
struct ChatShelf: Equatable, Sendable {
    var assistant: String
    var name: String
    var connected: Bool
    var rows: [ChatRow]
}

/// The chat of the pairing as the host holds it in memory, beside the store
/// it mirrors.
///
/// One owner: `PhoneHost`'s actor. `LinkCustody` works on it too, but only
/// when the link's storage is called, which happens inside a call the host
/// makes into the link: the same step, never beside it. That is why it is a
/// class without a lock.
final class ChatBook: @unchecked Sendable {
    struct NotLoaded: Error {}

    let store: any ChatStore
    /// The chat this book is of; nil when there is none.
    private(set) var scope: ChatScope?
    /// The rows were read from the store, and every change since was
    /// written to it. False: what is in `rows` may not be what is stored,
    /// and nothing is stored, sent or concluded until it is read again.
    private(set) var loaded = false
    private(set) var rows: [ChatRow] = []
    /// Something the interface shows has changed.
    var changed = false

    init(store: any ChatStore) {
        self.store = store
    }

    /// No chat, or another one: nothing of the one before stays in memory.
    func turn(to next: ChatScope?) {
        guard next != scope else { return }
        scope = next
        loaded = false
        rows = []
        changed = true
    }

    /// Reads the chat of the scope. A store that cannot be read leaves the
    /// book as it was: not loaded.
    @discardableResult
    func read() -> Bool {
        guard let scope else { return false }
        switch store.rows(of: scope.assistant) {
        case .value(let stored):
            // Rows of another pairing with this assistant, or of the time
            // before a wipe, are not this chat's: never shown in it, never
            // settled against this pairing's file.
            rows = stored.filter { $0.scope == scope }
        case .absent:
            rows = []
        case .unreadable:
            return false
        }
        loaded = true
        changed = true
        return true
    }

    /// What is in memory may not be what is stored (a write reported a
    /// failure and could not be read back): it is read again before use.
    func distrust() {
        loaded = false
    }

    /// The chat was erased from the store.
    func emptied() {
        rows = []
        loaded = false
        changed = true
    }

    func outgoing(_ itemID: String) -> ChatRow? {
        rows.first { $0.direction == .outgoing && $0.itemID == itemID }
    }

    /// Stores a row, then shows it. One that is stored already (the same
    /// id, or the same number of the stream) is shown once.
    func append(_ row: ChatRow) throws {
        guard loaded, row.scope == scope else { throw NotLoaded() }
        try store.add(row)
        adopt(row)
    }

    /// A row that is in the store: into memory, once.
    func adopt(_ row: ChatRow) {
        if rows.contains(where: { $0.localID == row.localID }) { return }
        if row.direction == .incoming, let number = row.number,
           rows.contains(where: { $0.direction == .incoming && $0.number == number }) { return }
        rows.append(row)
        changed = true
    }

    /// A state that must be on the disk before what it records is let go:
    /// written, then shown. Throws when it was not written.
    func settle(_ itemID: String, _ state: ChatRow.State, code: String?) throws {
        guard loaded, let scope, let index = rows.firstIndex(where: { $0.direction == .outgoing && $0.itemID == itemID }) else {
            throw NotLoaded()
        }
        try store.setState(state, code: code, itemID: itemID, scope: scope)
        set(index, state, code)
    }

    /// A state the link's file can always tell again (`queued`, "not
    /// sent", a draft): shown, and written if it can be. False: it is not
    /// on the disk; the next reading of the chat settles the row from the
    /// link's file all the same.
    @discardableResult
    func note(_ itemID: String, _ state: ChatRow.State, code: String?) -> Bool {
        guard let scope, let index = rows.firstIndex(where: { $0.direction == .outgoing && $0.itemID == itemID }) else { return false }
        guard rows[index].state != state || rows[index].code != code else { return true }
        let saved = loaded && (try? store.setState(state, code: code, itemID: itemID, scope: scope)) != nil
        set(index, state, code)
        return saved
    }

    /// The row is submitted again as a new item (the user asked): the new
    /// id is on the disk before anything is handed to the link. The row's
    /// state does not change here: it says what is known, and nothing new
    /// is known until the link's file holds the new item.
    /// (Fifth slice) an incoming row's code: written, then shown.
    func markIncoming(_ localID: String, code: String?) throws {
        guard loaded, let scope, let index = rows.firstIndex(where: { $0.direction == .incoming && $0.localID == localID }) else {
            throw NotLoaded()
        }
        try store.setIncomingCode(code, localID: localID, scope: scope)
        rows[index].code = code
        changed = true
    }

    func resubmit(localID: String, itemID: String) throws {
        guard loaded, let scope, let index = rows.firstIndex(where: { $0.direction == .outgoing && $0.localID == localID }) else {
            throw NotLoaded()
        }
        try store.resubmit(localID: localID, itemID: itemID, scope: scope)
        rows[index].itemID = itemID
        rows[index].code = nil
        changed = true
    }

    private func set(_ index: Int, _ state: ChatRow.State, _ code: String?) {
        guard rows[index].state != state || rows[index].code != code else { return }
        rows[index].state = state
        rows[index].code = code
        changed = true
    }
}
