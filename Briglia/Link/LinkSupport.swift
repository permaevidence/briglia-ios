import BrigliaLink
import CryptoKit
import Foundation

/// Something the app keeps on the phone, as it was found. "It is there and
/// cannot be read" is never the same as "it is not there": the first means
/// nothing is known, and nothing is concluded from it.
enum Stored<Value> {
    case absent
    case value(Value)
    case unreadable
}

/// The time, for the link layer. The app uses the system clock; the tests a
/// clock they move by hand.
protocol LinkClock: Sendable {
    func now() -> LinkTime
}

struct SystemLinkClock: LinkClock {
    func now() -> LinkTime {
        LinkTime(milliseconds: Int64((Date().timeIntervalSince1970 * 1000).rounded()))
    }
}

/// Random bytes that begin with bytes chosen by the caller.
///
/// `PhoneLink.compose` draws the id of a new item from the entropy source it
/// is handed. The app must know that id **before** the link saves the item,
/// so that the text is in the chat (under that id) before it is in the
/// link's file, and a crash between the two saves can be told apart later.
/// The host therefore draws the id itself and hands it over as the first
/// bytes; `PhoneHost.say` checks afterwards that the item really carries it.
struct LeadingEntropy: LinkEntropySource {
    private var leading: [UInt8]
    private var system = SystemEntropy()

    init(leading: [UInt8]) {
        self.leading = leading
    }

    mutating func nextBytes(_ count: Int) -> [UInt8] {
        var out: [UInt8] = []
        while out.count < count, !leading.isEmpty { out.append(leading.removeFirst()) }
        if out.count < count { out += system.nextBytes(count - out.count) }
        return out
    }
}

/// What the link's own file says, as far as the app reads it.
///
/// BrigliaLink says how many items wait (`PhoneLink.unanswered`) and not
/// which, and it lets an answered item go from its file without telling the
/// host first. The app needs both: which rows the link still holds (to
/// settle rows after a start, `PhoneHost.settleRows`), and what a save is
/// about to let go (`LinkCustody`). The file is the phone's own and carries
/// a version; a file that is not what this reader expects gives `nil`, and
/// nothing is concluded.
enum LinkFileProbe {
    struct UpdateItem: Equatable {
        let id: String
        let number: Int64
        let at: Int64
    }

    struct Contents: Equatable {
        var assistant: String?
        /// The assistant's name, as the pairing code gave it.
        var name = ""
        var paired = false
        /// The assistants whose chats the app owes an erase of.
        var duties: [String] = []
        /// The wipe generation the phone has applied.
        var generation: Int64 = 0
        /// Everything up to this number of the assistant's stream is stored.
        var have: Int64 = 0
        var nextNumber: Int64?
        /// Only requested when reconciling the update store. Never infer
        /// commands from chat text, even if it is valid control JSON.
        var updates: [UpdateItem] = []
        /// The items the assistant has not answered: number and item id
        /// (a text that travels in parts is several numbers of one id).
        var items: [(number: Int64, itemID: String)] = []

        static func == (one: Contents, other: Contents) -> Bool {
            one.assistant == other.assistant && one.name == other.name && one.paired == other.paired && one.duties == other.duties
                && one.generation == other.generation && one.have == other.have
                && one.nextNumber == other.nextNumber && one.updates == other.updates
                && one.items.map(\.number) == other.items.map(\.number) && one.items.map(\.itemID) == other.items.map(\.itemID)
        }
    }

    static func read(_ bytes: [UInt8], includeUpdates: Bool = false) -> Contents? {
        guard let document = try? LinkJSON.parse(bytes: bytes, maximumBytes: 64_000_000),
              document.member("v")?.integerValue == 1,
              let items = document.member("items")?.arrayValue else { return nil }
        var contents = Contents()
        contents.assistant = document.member("assistant")?.stringValue
        contents.name = document.member("name")?.stringValue ?? ""
        // Without the list of erases that are owed, a save that ends a
        // pairing cannot be told from one that ends it and erases its chat.
        guard let duties = document.member("erase")?.arrayValue else { return nil }
        for duty in duties {
            guard let key = duty.stringValue else { return nil }
            contents.duties.append(key)
        }
        if case .bool(let paired)? = document.member("paired") { contents.paired = paired }
        contents.generation = document.member("gen")?.integerValue ?? 0
        contents.have = document.member("have")?.integerValue ?? 0
        contents.nextNumber = document.member("next")?.integerValue
        for item in items {
            guard let id = item.member("mid")?.stringValue else { return nil }
            // Without its number an item cannot be told from another part
            // of the same text.
            contents.items.append((number: item.member("seq")?.integerValue ?? Int64(contents.items.count + 1), itemID: id))
            if includeUpdates, item.member("kind")?.integerValue == Int64(LinkEnvelope.controlKind),
               item.member("gen")?.integerValue == contents.generation,
               let number = item.member("seq")?.integerValue, let at = item.member("at")?.integerValue,
               let content = item.member("content")?.stringValue, let command = try? ControlMessage(content: content),
               let request = command.requestID, LinkText.same(request, id), PhoneCommand.excludesReplyFromChat(command) {
                contents.updates.append(UpdateItem(id: id, number: number, at: at))
            }
        }
        return contents
    }

    static func read(_ stored: LinkStored, includeUpdates: Bool = false) -> Contents? {
        switch stored {
        case .absent: return Contents()
        case .unreadable: return nil
        case .bytes(let bytes): return read(bytes, includeUpdates: includeUpdates)
        }
    }

    static func waitingItemIDs(in storage: any LinkStorage) -> Set<String>? {
        read(storage.load(.app)).map { Set($0.items.map(\.itemID)) }
    }
}

/// What the host knows about the call it is making into the link, which
/// the link's storage cannot see by itself.
enum LinkCall: Equatable {
    case other
    /// The assistant's answer about one numbered item is being handed
    /// over: what it says became of it.
    case answer(itemID: String, number: Int64, state: ChatRow.State, code: String?)
    /// The assistant's hello is being handed over. `lostThrough`: numbers
    /// up to this one no longer exist and were never delivered.
    case hello(lostThrough: Int64?)

    /// The words with which the assistant says it took a text (BrigliaLink's
    /// settled outcomes, without the refusal and without "uncertain").
    static let taken = ["message", "queued", "held", "buffered", "signin", "result"]

    /// What an answer of the assistant about one item says became of it.
    /// Only a word that settles the item says anything: "refused", one of
    /// the words for "taken", "uncertain", and "accepted", which is the
    /// assistant's counter speaking (the number is settled; what became of
    /// it is no longer kept). Every other word ("in_progress", "not_saved",
    /// "unresolved", "stale", "conflict", "expired", or one this build
    /// does not know) settles nothing and says nothing.
    static func answer(itemID: String, number: Int64, word: String, code: String?) -> LinkCall {
        if LinkText.same(word, "refused") { return .answer(itemID: itemID, number: number, state: .refused, code: code ?? "refused") }
        if LinkText.same(word, "uncertain") { return .answer(itemID: itemID, number: number, state: .unknown, code: ChatRow.uncertain) }
        if LinkText.same(word, "accepted") { return .answer(itemID: itemID, number: number, state: .settled, code: nil) }
        if taken.contains(where: { LinkText.same($0, word) }) { return .answer(itemID: itemID, number: number, state: .accepted, code: nil) }
        return .other
    }
}

/// The order between the chat and the link's file, kept where the host
/// controls it: in the link's storage.
///
/// BrigliaLink drops an answered item from its file and tells the host
/// afterwards. If the app ended in between, the chat row would not say
/// what became of its item, and "not in the file" would mean both "never
/// handed over" and "handed over and answered". So **before** a save of the
/// link's file is written, what it is about to let go is written to the
/// chat, durably:
///
/// - the terminal state of every outgoing row whose item leaves the file
///   (for a text in parts: when its last part leaves; a refusal at once);
/// - the "some messages were not delivered" notice, when the save moves
///   the position past numbers that were lost.
///
/// When that cannot be written (the write fails, or the chat is not
/// loaded), the save is refused: it throws before anything is written.
/// BrigliaLink reads the file back, finds it as it was, and keeps the item
/// (or does not take the hello): the assistant answers again when the item
/// is sent again under its same number, or the hello is asked again.
///
/// **A save that ends the pairing** (a removal on the computer, "forget")
/// is the last moment the link's file says which texts were still on their
/// way: the next document is empty. Unless that very save records the duty
/// to erase the chat ("remove and erase", "forget and delete"), the chat
/// stays on the phone, so before the save is written the chat store is
/// told, in one durable step (`ChatStore.endPairing`): the assistant is one
/// the phone keeps a chat of, and every text of the pairing that was not
/// answered says what is known about it from then on (the file held it:
/// not known, it may have reached the computer; a draft the file did not
/// hold: not sent). When that cannot be written the save is refused and
/// the pairing stands: the computer tells a removed phone again, and
/// "forget" can be asked again.
///
/// A save that raises the wipe generation settles nothing: the link owes
/// the erase of that chat from the same save.
///
/// One owner: `PhoneHost`'s actor. It is called only from inside a call
/// the host makes into the link.
final class LinkCustody: @unchecked Sendable {
    enum Refusal: Error, Equatable {
        /// The link's file, as it is or as it would be, is not what the
        /// reader expects: what the save lets go cannot be told.
        case unrecognised
        /// The chat of this file is not loaded.
        case chatNotLoaded
        /// The chat could not be written.
        case chatNotWritten
    }

    let book: ChatBook
    private let clock: any LinkClock
    /// Set by the host around the call it makes; `.other` otherwise.
    var call = LinkCall.other
    /// The pairing of this moment: its device key (hex). Set by the host
    /// whenever the key is; the link's file does not say it.
    var device: String?
    /// A save that ends a pairing was let through with its chat kept,
    /// since the host last asked: what the phone keeps has changed.
    private var endedPairing = false

    /// Whether a pairing ended with its chat kept since this was last asked.
    func takeEndedPairing() -> Bool {
        defer { endedPairing = false }
        return endedPairing
    }
    /// A save that ends a pairing was refused since the host last asked:
    /// the chat could not be told, and the pairing stands.
    private var refusedEnding = false

    func takeRefusedEnding() -> Bool {
        defer { refusedEnding = false }
        return refusedEnding
    }
    /// What the assistant said became of an item whose leaving could not
    /// be recorded then (the save was refused, or other parts of the text
    /// were still waiting). The assistant says it once: when the item
    /// leaves later by the counter alone, this is what became of it.
    /// Memory: without it the row says `settled`, which is true as well.
    private var heard: [String: (state: ChatRow.State, code: String?)] = [:]
    /// Saves of the link's file that were refused.
    private(set) var refusals = 0
    /// A write of the link's file failed since the host last asked.
    private var failedWrite = false

    /// The storage under the custody could not write the link's file.
    func noteFailedWrite() {
        failedWrite = true
    }

    /// Whether a write of the link's file failed since this was last asked.
    /// Such a write may have left its copy beside the file, or replaced the
    /// file without the directory's flush: the host sweeps (`PhoneHost.sweep`).
    func takeFailedWrite() -> Bool {
        defer { failedWrite = false }
        return failedWrite
    }

    init(book: ChatBook, clock: any LinkClock) {
        self.book = book
        self.clock = clock
    }

    /// Another chat, or none: what was heard about the one before is void.
    func forget() {
        heard = [:]
    }

    /// The link's file is about to be replaced by `next`; `current` is the
    /// file as it is. Throws to refuse the save.
    func prepare(current: LinkStored, next: [UInt8]) throws {
        do {
            try settle(current: current, next: next)
        } catch {
            refusals += 1
            throw error
        }
    }

    private func settle(current: LinkStored, next: [UInt8]) throws {
        if case .answer(let itemID, _, let said, let why) = call, said != .settled { heard[itemID] = (said, why) }
        guard let before = LinkFileProbe.read(current), let after = LinkFileProbe.read(next) else { throw Refusal.unrecognised }
        if before.paired, let former = before.assistant, !(after.paired && after.assistant.map({ LinkText.same($0, former) }) == true) {
            // The pairing ends in this save. With the duty to erase its
            // chat in the same save there is nothing to keep.
            if after.duties.contains(where: { LinkText.same($0, former) }) { return }
            // Otherwise the chat stays: its rows say what became of them,
            // and the assistant is remembered, before the file forgets both.
            // (A pairing whose device key is gone has no row that could be
            // named: nothing was ever sent or received under it. It must
            // still be possible to end it, so only the assistant is
            // remembered then. A row of an ended pairing that says "on its
            // way" is shown as not known whatever happens here.)
            let device = self.device ?? ""
            let assistant = (try? LinkPublicKey(hex: former))?.hex ?? former
            do {
                try book.store.endPairing(
                    ChatScope(assistant: assistant, device: device, wipe: before.generation), name: before.name,
                    held: Set(before.items.map(\.itemID)), at: clock.now().milliseconds)
            } catch {
                refusedEnding = true
                // The write reported a failure and may have been written
                // all the same (the store promises nothing then): the
                // pairing stands, and the rows may say on the disk what
                // became of a pairing that did not end. The book is read
                // again and its rows are settled from the link's file
                // again (which still holds every item), before anything
                // else is stored, sent or concluded.
                book.distrust()
                throw Refusal.chatNotWritten
            }
            // What the book holds is not what is stored any more. (If the
            // save of the link's file fails after this, the pairing stands
            // and the rows are read and settled from the file again.)
            book.distrust()
            endedPairing = true
            return
        }
        // The same chat on both sides of the save, or there is nothing to settle.
        guard before.paired, after.paired, let assistant = after.assistant, let former = before.assistant,
              LinkText.same(assistant, former), before.generation == after.generation else { return }
        let staying = Set(after.items.map(\.number))
        let leaving = before.items.filter { !staying.contains($0.number) }
        var lost: Int64?
        if case .hello(let through?) = call, after.have > before.have, after.have == through { lost = through }
        guard !leaving.isEmpty || lost != nil else { return }
        // From here on the chat must be this file's, and in memory as it is stored.
        guard book.loaded, let scope = book.scope, LinkText.same(scope.assistant, assistant), scope.wipe == after.generation else {
            throw Refusal.chatNotLoaded
        }
        do {
            if let lost {
                try book.append(ChatRow(
                    localID: StableID.make("lost", scope.assistant, scope.device, String(scope.wipe), String(lost)), scope: scope,
                    direction: .incoming, number: nil, itemID: "lost-\(lost)", role: "notice", kind: .lost, text: "",
                    sentAt: clock.now().milliseconds, state: .shown, code: nil))
            }
            var seen: Set<String> = []
            for item in leaving where seen.insert(item.itemID).inserted {
                // An item that is no text of the chat has no row to settle.
                guard let row = book.outgoing(item.itemID) else { continue }
                let numbers = leaving.filter { $0.itemID == item.itemID }.map(\.number)
                // Only the assistant's counter says the item is settled,
                // unless its answer about this very item says more (now,
                // or earlier in this run).
                var state = ChatRow.State.settled
                var code: String?
                if case .answer(let itemID, let number, let said, let why) = call, LinkText.same(itemID, item.itemID), numbers.contains(number) {
                    state = said
                    code = why
                }
                if state == .settled, let said = heard[item.itemID] {
                    state = said.state
                    code = said.code
                }
                if state == .accepted || state == .settled {
                    // A text is received when every part of it is.
                    if after.items.contains(where: { $0.itemID == item.itemID }) { continue }
                    // What the row says already stands when it says more:
                    // a refusal or "not known" of an earlier part, and
                    // "the assistant took it" against the counter alone.
                    if row.state == .unknown || (row.state == .refused && row.code != ChatRow.unsent) { continue }
                    if row.state == .accepted { continue }
                }
                try book.settle(item.itemID, state, code: code)
                heard[item.itemID] = nil
            }
        } catch {
            throw Refusal.chatNotWritten
        }
    }
}

/// The link's storage with the chat's custody in front of it: see `LinkCustody`.
struct CustodyStorage: LinkStorage {
    var files: any PhoneLinkFiles
    let custody: LinkCustody

    func load(_ file: LinkFile) -> LinkStored { files.load(file) }

    mutating func save(_ file: LinkFile, _ bytes: [UInt8]) throws {
        // The chat first, then the link's file: never the other way round.
        if file == .app { try custody.prepare(current: files.load(file), next: bytes) }
        do {
            try files.save(file, bytes)
        } catch {
            if file == .app { custody.noteFailedWrite() }
            throw error
        }
    }
}

/// Ids that are the same every time they are made from the same parts.
enum StableID {
    static func make(_ parts: String...) -> String {
        var bytes = Array(SHA256.hash(data: Data(parts.joined(separator: "\n").utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0f | 0x80
        bytes[8] = bytes[8] & 0x3f | 0x80
        let uuid = bytes.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }
        return uuid.uuidString
    }
}

/// How much the relays have delivered that the host has not taken yet
/// (plan §9.3; the CLI's relay set has the same two numbers): reading
/// stops when `highWater` frames wait, and starts again when no more than
/// `lowWater` do. Only frames are counted and held back. That a connection
/// opened or ended is always passed on: the host's session rule depends on
/// every one of those.
///
/// The sockets ask it from their own threads; the host answers from its own.
final class ReadingGate: @unchecked Sendable {
    static let highWater = 64
    static let lowWater = 16

    private let lock = NSLock()
    private var waiting = 0
    private var paused = false
    private var pauseCount = 0
    private var peak = 0

    /// A frame is on its way to the host. False: read no more until told.
    func arrived() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        waiting += 1
        peak = max(peak, waiting)
        if waiting >= ReadingGate.highWater, !paused {
            paused = true
            pauseCount += 1
        }
        return !paused
    }

    /// The host took a frame. True: reading was stopped and may go on now.
    func taken() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        waiting = max(waiting - 1, 0)
        guard paused, waiting <= ReadingGate.lowWater else { return false }
        paused = false
        return true
    }

    var pauses: Int { lock.lock(); defer { lock.unlock() }; return pauseCount }
    /// Reading is stopped right now: what the relays sent since is unread.
    var isPaused: Bool { lock.lock(); defer { lock.unlock() }; return paused }
    /// The most frames that ever waited at once.
    var most: Int { lock.lock(); defer { lock.unlock() }; return peak }
}

/// Whether one socket reads on after a frame, when its owner may say "no
/// more" in answer to a frame and "go on" from another thread at any time.
/// Not thread-safe by itself: the socket holds its own lock around it.
struct ReadSwitch {
    private var parked = false
    private var asked = false

    /// A frame is about to be handed to the owner.
    mutating func delivering() {
        asked = false
    }

    /// The owner answered the frame. True: read the next one now. False:
    /// the socket is parked until `resume` says otherwise.
    mutating func delivered(more: Bool) -> Bool {
        if more || asked {
            asked = false
            return true
        }
        parked = true
        return false
    }

    /// The owner wants reading to go on. True: the socket was parked and
    /// must read now. False: it is reading, or it is handing a frame over
    /// this very moment and will read on when the owner has answered it.
    mutating func resume() -> Bool {
        if parked {
            parked = false
            return true
        }
        asked = true
        return false
    }
}

/// Work that is done one piece after the other, in the order it was asked
/// for. The interface asks the host for things from the main thread, and
/// each request is a task of its own: without this, two texts sent in quick
/// succession could reach the host in the other order.
final class SerialTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Task<Void, Never>?

    func add(_ work: @escaping @Sendable () async -> Void) {
        lock.lock()
        defer { lock.unlock() }
        let previous = last
        last = Task {
            await previous?.value
            await work()
        }
    }
}
