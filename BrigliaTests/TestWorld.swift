import BrigliaLink
import Foundation
import XCTest
#if BRIGLIA_MODEL_TESTS
import PeerCore
#endif

// The laboratory of the link layer's tests: a clock the test moves, stores
// that can be made to fail, and a world with a relay and an assistant in
// memory (the test peer's own core, `tools/testpeer/Sources/PeerCore`).
// Synthetic keys only; nothing leaves the process.

final class ManualClock: LinkClock, @unchecked Sendable {
    private let lock = NSCondition()
    private var milliseconds: Int64 = 1_800_000_000_000
    private var held = false
    private var waiters = 0

    func now() -> LinkTime {
        lock.lock()
        defer { lock.unlock() }
        // A test can make whoever asks the time wait: that is how a test
        // keeps the host busy (the host asks the time in every step).
        waiters += 1
        while held { lock.wait() }
        waiters -= 1
        return LinkTime(milliseconds: milliseconds)
    }

    /// The time, without waiting: for the test and for the relay and the
    /// assistant of the test's world, which are never kept waiting.
    var current: LinkTime {
        lock.lock()
        defer { lock.unlock() }
        return LinkTime(milliseconds: milliseconds)
    }

    /// From now on whoever asks the time through `now()` (the host) waits,
    /// until `release`.
    func hold() { lock.lock(); held = true; lock.unlock() }
    func release() { lock.lock(); held = false; lock.broadcast(); lock.unlock() }
    /// How many are waiting for the time.
    var waiting: Int { lock.lock(); defer { lock.unlock() }; return waiters }

    func advance(seconds: Double) {
        lock.lock()
        milliseconds += Int64(seconds * 1000)
        lock.unlock()
    }
}

final class MemoryKeyStore: PhoneKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: LinkSecretKey?
    private var unreadable = false
    private var failing = false
    /// The next save replaces the key and then throws.
    private var failingAfterWriting = false
    private(set) var saves = 0

    func setUnreadable(_ value: Bool) { lock.lock(); unreadable = value; lock.unlock() }
    func setFailing(_ value: Bool, afterWriting: Bool = false) {
        lock.lock()
        failing = value && !afterWriting
        failingAfterWriting = value && afterWriting
        lock.unlock()
    }
    var current: LinkSecretKey? { lock.lock(); defer { lock.unlock() }; return key }

    func load() -> Stored<LinkSecretKey> {
        lock.lock()
        defer { lock.unlock() }
        if unreadable { return .unreadable }
        return key.map { .value($0) } ?? .absent
    }

    func delete() throws {
        lock.lock()
        defer { lock.unlock() }
        if failing { throw TestFailure.injected }
        key = nil
        unreadable = false
    }

    func save(_ key: LinkSecretKey) throws {
        lock.lock()
        defer { lock.unlock() }
        if failing { throw TestFailure.injected }
        self.key = key
        saves += 1
        if failingAfterWriting { throw TestFailure.injected }
    }
}

enum TestFailure: Error {
    case injected
}

/// The link's file, in memory, with the failures a disk can have.
final class MemoryDisk: @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: [UInt8]] = [:]
    /// The next saves throw and write nothing.
    private var failBeforeWrite = 0
    /// The next saves replace the file and then throw.
    private var failAfterWrite = 0
    /// Every save for which this holds (the file as it is, the file as it
    /// would be) throws and writes nothing, until it is taken away.
    private var failWhere: (([UInt8]?, [UInt8]) -> Bool)?
    private var unreadable = false
    private(set) var saves = 0
    /// Copies of the document an interrupted write left beside the file.
    private var leftovers: [[UInt8]] = []
    private var failSweeps = 0

    func failSaves(where condition: (([UInt8]?, [UInt8]) -> Bool)?) {
        lock.lock()
        failWhere = condition
        lock.unlock()
    }

    /// (Engine-sync slice, Codex round 1, R1) every save for which this
    /// holds (the file as it is, the file as it would be) replaces the file
    /// and then throws, until it is taken away: a write that is on the disk
    /// and reported as failed, its file readable.
    func failSavesAfterWriting(where condition: (([UInt8]?, [UInt8]) -> Bool)?) {
        lock.lock()
        failAfterWhere = condition
        lock.unlock()
    }
    private var failAfterWhere: (([UInt8]?, [UInt8]) -> Bool)?

    /// As when the app ended inside a write: a copy of the file stays beside it.
    func leaveCopy() {
        lock.lock()
        leftovers.append(files[LinkFile.app.rawValue] ?? [])
        lock.unlock()
    }

    var copies: [[UInt8]] { lock.lock(); defer { lock.unlock() }; return leftovers }
    func failNextSweeps(_ count: Int) { lock.lock(); failSweeps = count; lock.unlock() }

    func sweep() throws {
        lock.lock()
        defer { lock.unlock() }
        if failSweeps > 0 {
            failSweeps -= 1
            throw TestFailure.injected
        }
        leftovers = []
    }

    /// `thenUnreadable`: from the failing save on the file cannot be read
    /// (the save reports a failure and cannot be read back).
    func failNextSaves(_ count: Int, afterWriting: Bool = false, thenUnreadable: Bool = false) {
        lock.lock()
        if afterWriting { failAfterWrite = count } else { failBeforeWrite = count }
        unreadableAfterFailure = thenUnreadable
        lock.unlock()
    }
    private var unreadableAfterFailure = false

    func setUnreadable(_ value: Bool) { lock.lock(); unreadable = value; lock.unlock() }

    func bytes(_ file: LinkFile) -> [UInt8]? { lock.lock(); defer { lock.unlock() }; return files[file.rawValue] }

    func load(_ file: LinkFile) -> LinkStored {
        lock.lock()
        defer { lock.unlock() }
        if unreadable { return .unreadable }
        return files[file.rawValue].map { .bytes($0) } ?? .absent
    }

    func save(_ file: LinkFile, _ bytes: [UInt8]) throws {
        lock.lock()
        defer { lock.unlock() }
        if failBeforeWrite > 0 {
            failBeforeWrite -= 1
            if unreadableAfterFailure { unreadable = true }
            throw TestFailure.injected
        }
        if let condition = failWhere, condition(files[file.rawValue], bytes) { throw TestFailure.injected }
        let failAfter = failAfterWhere.map { $0(files[file.rawValue], bytes) } ?? false
        files[file.rawValue] = bytes
        saves += 1
        if failAfter { throw TestFailure.injected }
        if failAfterWrite > 0 {
            failAfterWrite -= 1
            if unreadableAfterFailure { unreadable = true }
            throw TestFailure.injected
        }
    }
}

struct MemoryLinkStorage: PhoneLinkFiles {
    let disk: MemoryDisk
    func removeAbandonedWrites() throws { try disk.sweep() }
    func load(_ file: LinkFile) -> LinkStored { disk.load(file) }
    mutating func save(_ file: LinkFile, _ bytes: [UInt8]) throws { try disk.save(file, bytes) }
}

/// A real chat store (SQLite, in a temporary directory) whose writes can be
/// made to fail before they reach it.
final class FaultyChatStore: ChatStore, @unchecked Sendable {
    let inner: any ChatStore
    private let lock = NSLock()
    private var failAdds = 0
    /// The next adds reach the store and then throw.
    private var failAddsAfterWriting = 0
    private var failStates = 0
    /// The next state writes reach the store and then throw.
    private var failStatesAfterWriting = 0
    /// The same for the writes of a new item id (`resubmit`).
    private var failResubmits = 0
    private var failResubmitsAfterWriting = 0
    private var failErases = 0
    /// The next erases reach the store and then throw.
    private var failErasesAfterWriting = 0
    /// The next writes that end a pairing (`endPairing`) fail: before
    /// they reach the store, or after.
    private var failEndings = 0
    private var failEndingsAfterWriting = 0
    /// The same for a text of an ended pairing that is sent again (`carry`).
    private var failCarries = 0
    private var failCarriesAfterWriting = 0
    /// The next requests to delete a chat cannot be recorded (`owe`).
    private var failOwes = 0
    /// The next requests to delete a chat are recorded and then throw.
    private var failOwesAfterWriting = 0
    private var failReleases = 0
    private var unreadable = false
    /// Only the list of requests to delete a chat cannot be read.
    private var dutiesUnreadable = false
    /// How often an erase of what is from before a wipe reached the store.
    private(set) var purgesTried = 0
    /// How often a pairing's end was written.
    private(set) var endings = 0

    init(inner: any ChatStore) {
        self.inner = inner
    }

    func failNextAdds(_ count: Int, afterWriting: Bool = false) {
        lock.lock()
        if afterWriting { failAddsAfterWriting = count } else { failAdds = count }
        lock.unlock()
    }
    func failNextStates(_ count: Int, afterWriting: Bool = false) {
        lock.lock()
        if afterWriting { failStatesAfterWriting = count } else { failStates = count }
        lock.unlock()
    }
    func failNextResubmits(_ count: Int, afterWriting: Bool = false) {
        lock.lock()
        if afterWriting { failResubmitsAfterWriting = count } else { failResubmits = count }
        lock.unlock()
    }
    func failNextErases(_ count: Int, afterWriting: Bool = false) {
        lock.lock()
        if afterWriting { failErasesAfterWriting = count } else { failErases = count }
        lock.unlock()
    }
    func failNextEndings(_ count: Int, afterWriting: Bool = false) {
        lock.lock()
        if afterWriting { failEndingsAfterWriting = count } else { failEndings = count }
        lock.unlock()
    }
    func failNextCarries(_ count: Int, afterWriting: Bool = false) {
        lock.lock()
        if afterWriting { failCarriesAfterWriting = count } else { failCarries = count }
        lock.unlock()
    }
    func failNextOwes(_ count: Int, afterWriting: Bool = false) {
        lock.lock()
        if afterWriting { failOwesAfterWriting = count } else { failOwes = count }
        lock.unlock()
    }
    func setDutiesUnreadable(_ value: Bool) { lock.lock(); dutiesUnreadable = value; dutiesReadsLeft = nil; lock.unlock() }
    /// The next `reads` reads of the deletion list succeed; every one after
    /// them cannot be read, until `setDutiesUnreadable(false)`.
    private var dutiesReadsLeft: Int?
    private(set) var dutiesReads = 0
    func setDutiesReadable(reads: Int) { lock.lock(); dutiesReadsLeft = reads; lock.unlock() }
    func failNextReleases(_ count: Int) { lock.lock(); failReleases = count; lock.unlock() }
    func setUnreadable(_ value: Bool) { lock.lock(); unreadable = value; lock.unlock() }

    private func take(_ counter: inout Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard counter > 0 else { return false }
        counter -= 1
        return true
    }

    func rows(of assistant: String) -> Stored<[ChatRow]> {
        lock.lock()
        let blocked = unreadable
        lock.unlock()
        return blocked ? .unreadable : inner.rows(of: assistant)
    }
    var updateRequests: any UpdateRequestStore { inner.updateRequests }

    func add(_ row: ChatRow) throws {
        if take(&failAdds) { throw TestFailure.injected }
        try inner.add(row)
        if take(&failAddsAfterWriting) { throw TestFailure.injected }
    }

    func setState(_ state: ChatRow.State, code: String?, itemID: String, scope: ChatScope) throws {
        if take(&failStates) { throw TestFailure.injected }
        try inner.setState(state, code: code, itemID: itemID, scope: scope)
        if take(&failStatesAfterWriting) { throw TestFailure.injected }
    }

    #if !OLDCODE
    /// (Slice 5, round 2) the next incoming-code writes fail before they reach the store.
    private var failIncomingCodes = 0
    func failNextIncomingCodes(_ count: Int) { lock.lock(); failIncomingCodes = count; lock.unlock() }
    func setIncomingCode(_ code: String?, localID: String, scope: ChatScope) throws {
        if take(&failIncomingCodes) { throw TestFailure.injected }
        try inner.setIncomingCode(code, localID: localID, scope: scope)
    }
    #endif

    func resubmit(localID: String, itemID: String, scope: ChatScope) throws {
        if take(&failResubmits) { throw TestFailure.injected }
        try inner.resubmit(localID: localID, itemID: itemID, scope: scope)
        if take(&failResubmitsAfterWriting) { throw TestFailure.injected }
    }

    func erase(assistant: String) throws {
        if take(&failErases) { throw TestFailure.injected }
        try inner.erase(assistant: assistant)
        if take(&failErasesAfterWriting) { throw TestFailure.injected }
    }

    func eraseChat(continuing scope: ChatScope, file: LinkFileProbe.Contents) throws {
        if take(&failErases) { throw TestFailure.injected }
        try inner.eraseChat(continuing: scope, file: file)
        if take(&failErasesAfterWriting) { throw TestFailure.injected }
    }

    func erase(assistant: String, before wipe: Int64) throws {
        if take(&failErases) { throw TestFailure.injected }
        lock.lock()
        purgesTried += 1
        lock.unlock()
        try inner.erase(assistant: assistant, before: wipe)
        if take(&failErasesAfterWriting) { throw TestFailure.injected }
    }

    // NEW-STORE-API-BEGIN (the purge duty: not in the store of e40bfa7)
    /// The next records of a purge that is owed cannot be written.
    private var failOwePurges = 0
    func failNextOwePurges(_ count: Int) { lock.lock(); failOwePurges = count; lock.unlock() }

    func owePurge(assistant: String, before wipe: Int64) throws {
        if take(&failOwePurges) { throw TestFailure.injected }
        try inner.owePurge(assistant: assistant, before: wipe)
    }

    func purges() -> Stored<[Purge]> {
        lock.lock()
        let blocked = unreadable
        lock.unlock()
        return blocked ? .unreadable : inner.purges()
    }

    func releasePurge(assistant: String, before wipe: Int64) throws { try inner.releasePurge(assistant: assistant, before: wipe) }
    // NEW-STORE-API-END

    func known() -> Stored<[KnownChat]> {
        lock.lock()
        let blocked = unreadable
        lock.unlock()
        return blocked ? .unreadable : inner.known()
    }

    func endPairing(_ scope: ChatScope, name: String, held: Set<String>, at: Int64) throws {
        if take(&failEndings) { throw TestFailure.injected }
        try inner.endPairing(scope, name: name, held: held, at: at)
        lock.lock()
        endings += 1
        lock.unlock()
        if take(&failEndingsAfterWriting) { throw TestFailure.injected }
    }

    func carry(localID: String, as row: ChatRow) throws {
        if take(&failCarries) { throw TestFailure.injected }
        try inner.carry(localID: localID, as: row)
        if take(&failCarriesAfterWriting) { throw TestFailure.injected }
    }

    func owe(assistant: String) throws {
        if take(&failOwes) { throw TestFailure.injected }
        try inner.owe(assistant: assistant)
        if take(&failOwesAfterWriting) { throw TestFailure.injected }
    }

    func owed() -> Stored<[String]> {
        lock.lock()
        var blocked = unreadable || dutiesUnreadable
        if !blocked, let left = dutiesReadsLeft {
            if left > 0 { dutiesReadsLeft = left - 1 } else { blocked = true }
        }
        if !blocked { dutiesReads += 1 }
        lock.unlock()
        return blocked ? .unreadable : inner.owed()
    }

    func release(assistant: String) throws {
        if take(&failReleases) { throw TestFailure.injected }
        try inner.release(assistant: assistant)
    }
}

/// What the host told the interface.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var lastRows: [ChatRow] = []
    private var lastShelf: ChatShelf?
    private var lastSnapshot = PhoneHost.Snapshot()
    private var problemTexts: [String] = []
    /// A front the host's reports go on to (the interface's side, in tests).
    private var forward: (@Sendable (PhoneHost.Update) -> Void)?

    func forward(to next: @escaping @Sendable (PhoneHost.Update) -> Void) {
        lock.lock()
        forward = next
        lock.unlock()
    }

    func take(_ update: PhoneHost.Update) {
        lock.lock()
        switch update {
        case .state(let snapshot, let chat):
            lastSnapshot = snapshot
            if let chat {
                lastRows = chat.rows
                lastShelf = chat.shelf
            }
        case .problem(let text): problemTexts.append(text)
        default: break
        }
        let next = forward
        lock.unlock()
        next?(update)
    }

    var rows: [ChatRow] { lock.lock(); defer { lock.unlock() }; return lastRows }
    /// What the phone keeps of the assistant on the screen, as last reported.
    var shelf: ChatShelf? { lock.lock(); defer { lock.unlock() }; return lastShelf }
    var snapshot: PhoneHost.Snapshot { lock.lock(); defer { lock.unlock() }; return lastSnapshot }
    var problems: [String] { lock.lock(); defer { lock.unlock() }; return problemTexts }
}

/// A relay and an assistant in memory, and sockets into the relay. All of
/// it lives on one queue; the sockets' events go to the host as a real
/// socket's would (from another thread, in order).
final class TestWorld: @unchecked Sendable {
    static let address = "ws://127.0.0.1:7447"
    /// (Engine-sync slice) a second relay of the world, with the assistant on
    /// it once the test says so (`openSecondRelay`): the new set of a relay
    /// change. (Port 7448 is `HandRelay`'s.)
    static let secondPort = 7449
    static let secondAddress = "ws://127.0.0.1:\(secondPort)"

    let clock: ManualClock
    private let queue = DispatchQueue(label: "test-world")
    private let room: RelayRoom
    private let secondRoom: RelayRoom
    private let assistant: PeerAssistant
    /// Another assistant on the same relay (another computer, or the same
    /// one after "Reset phone link"): another identity.
    private var others: [PeerAssistant] = []
    private let lock = NSLock()
    private var offline = false
    private var sockets: [ObjectIdentifier: WorldSocket] = [:]
    private var opened = 0
    /// A second relay of the pairing, which the test answers by hand
    /// (set before pairing, with an offer that names both relays).
    var hand: HandRelay?

    init(clock: ManualClock) {
        self.clock = clock
        #if !OLDCODE
        // (Fifth slice) no blob request of a test leaves loopback.
        BlobHTTP.networkGuard = true
        #endif
        room = RelayRoom(address: TestWorld.address)
        secondRoom = RelayRoom(address: TestWorld.secondAddress)
        assistant = PeerAssistant(name: "Bree", relayAddress: TestWorld.address, room: room)
        queue.sync { assistant.start(now: clock.current) }
    }

    /// Works on the relay and the assistant, on their queue.
    @discardableResult
    func act<T>(_ body: (RelayRoom, PeerAssistant, LinkTime) throws -> T) rethrows -> T {
        try queue.sync {
            let value = try body(room, assistant, clock.current)
            drainAll()
            return value
        }
    }

    /// On the world's queue: every assistant takes what the relay has for it.
    private func drainAll() {
        assistant.drainFrames(now: clock.current)
        for other in others { other.drainFrames(now: clock.current) }
    }

    /// Another assistant identity on the same relay, started.
    func addAssistant(name: String) -> PeerAssistant {
        queue.sync {
            let other = PeerAssistant(name: name, relayAddress: TestWorld.address, room: room)
            other.start(now: clock.current)
            others.append(other)
            return other
        }
    }

    /// Works on another assistant of this world, on the world's queue.
    @discardableResult
    func act<T>(on other: PeerAssistant, _ body: (PeerAssistant, LinkTime) throws -> T) rethrows -> T {
        try queue.sync {
            let value = try body(other, clock.current)
            drainAll()
            return value
        }
    }

    /// Time passes for every assistant of the world.
    func tickAssistants() {
        queue.sync {
            assistant.tick(now: clock.current)
            for other in others { other.tick(now: clock.current) }
            drainAll()
        }
    }

    func offer() throws -> String { try act { _, assistant, now in try assistant.offer(now: now) } }
    var texts: [String] { act { _, assistant, _ in assistant.texts } }
    var textIDs: [String] { act { _, assistant, _ in assistant.textIDs } }
    var device: LinkDevice? { act { _, assistant, _ in assistant.devices.first } }
    var connections: Int { lock.lock(); defer { lock.unlock() }; return sockets.count }
    var everOpened: Int { lock.lock(); defer { lock.unlock() }; return opened }

    /// The relay sends this many frames to every connected phone, as fast
    /// as its sockets take them (a relay that floods). The frames are
    /// notices: they mean nothing to the link.
    func flood(_ count: Int) {
        lock.lock()
        let all = Array(sockets.values)
        lock.unlock()
        queue.async {
            for socket in all {
                for number in 0..<count { socket.push(#"["NOTICE","flood \#(number)"]"#) }
            }
        }
    }

    /// Frames handed to the phone's sockets' owner, and frames the sockets
    /// hold back because the owner said "no more".
    var framesHandedOver: Int { queue.sync { handedOver } }
    var framesHeldBack: Int { lock.lock(); let all = Array(sockets.values); lock.unlock(); return queue.sync { all.reduce(0) { $0 + $1.heldBack } } }
    fileprivate var handedOver = 0
    fileprivate var handedEvents: [String] = []
    fileprivate func countFrame(_ frame: String) {
        handedOver += 1
        // Which event it carries, if it is one: `["EVENT","<subscription>",{"id":"…`.
        guard frame.hasPrefix(#"["EVENT""#), let start = frame.range(of: #""id":""#) else { return }
        handedEvents.append(String(frame[start.upperBound...].prefix(64)))
    }
    /// The ids of the events the relay handed to the phone, in the order
    /// it did, each as often as it did.
    var eventsHandedOver: [String] { queue.sync { handedEvents } }

    /// The pairing code of `offer()`, naming the second relay as well.
    func offerNamingBothRelays() throws -> String {
        let offer = try PairingOffer(payload: try self.offer())
        return try PairingOffer(
            assistant: offer.assistant, relays: [TestWorld.address, HandRelay.address], secret: offer.secret, name: offer.name,
            expiresAt: offer.expiresAt).payload()
    }
    fileprivate func onQueue(_ work: @escaping () -> Void) { queue.async(execute: work) }

    /// No relay can be reached (new connections fail), or it can again.
    func setOffline(_ value: Bool) {
        lock.lock()
        offline = value
        lock.unlock()
    }

    /// Every connection breaks.
    func dropConnections() {
        lock.lock()
        let all = Array(sockets.values)
        sockets = [:]
        lock.unlock()
        for socket in all { socket.broken() }
    }

    fileprivate func open(_ socket: WorldSocket) {
        queue.async { [self] in
            lock.lock()
            let refused = offline
            if !refused {
                sockets[ObjectIdentifier(socket)] = socket
                opened += 1
                if socket.second { openedSecond += 1 }
            }
            lock.unlock()
            guard !refused else {
                _ = socket.deliver(.closed)
                return
            }
            _ = socket.deliver(.opened)
            socket.client = room(of: socket).attach { [weak socket] frame in socket?.push(frame) }
            drainAll()
        }
    }

    /// (Fourth slice, round 1, R2) while true, what the phone sends is lost on
    /// the way (the relay never has it, and never says OK to it).
    func loseSends(_ value: Bool) { lock.lock(); losingSends = value; lock.unlock() }
    private var losingSends = false

    fileprivate func send(_ frame: String, from socket: WorldSocket) {
        lock.lock()
        let lost = losingSends
        lock.unlock()
        if lost { return }
        queue.async { [self] in
            guard let client = socket.client else { return }
            room(of: socket).receive(Array(frame.utf8), from: client, now: clock.current)
            drainAll()
        }
    }

    fileprivate func close(_ socket: WorldSocket) {
        lock.lock()
        sockets[ObjectIdentifier(socket)] = nil
        lock.unlock()
        queue.async { [self] in
            if let client = socket.client { room(of: socket).detach(client) }
            socket.client = nil
        }
    }

    var factory: any RelaySocketFactory { WorldSocketFactory(world: self) }

    // MARK: A relay change (engine-sync slice; the CLI's S11)

    /// The assistant is on the second relay too (it dials the old set and
    /// the new one while phones adopt the change).
    func openSecondRelay() {
        act { _, assistant, now in assistant.listen(on: secondRoom, address: TestWorld.secondAddress, now: now) }
    }

    /// Returns when what the world's queue had to do (connections opened,
    /// frames delivered) is done.
    func settle() { queue.sync {} }

    /// The assistant no longer dials its first relay.
    func leaveFirstRelay() { act { _, assistant, _ in assistant.leaveFirstRelay() } }

    /// The assistant announces a relay set to every paired phone.
    func announceRelays(_ set: [String], version: Int64) throws {
        try act { _, assistant, now in try assistant.announceRelays(set, version: version, now: now) }
    }

    /// Connections of the phone to each relay now, and ever opened.
    var firstConnections: Int { lock.lock(); defer { lock.unlock() }; return sockets.values.filter { !$0.second }.count }
    var secondConnections: Int { lock.lock(); defer { lock.unlock() }; return sockets.values.filter { $0.second }.count }
    var secondEverOpened: Int { lock.lock(); defer { lock.unlock() }; return openedSecond }
    fileprivate var openedSecond = 0
    /// What the assistant heard of presence, in order, and its registrations.
    var presenceHeard: [String] { act { _, assistant, _ in assistant.presenceHeard } }
    var pushRegistrations: [(device: String, token: String, capability: String, environment: String)] {
        act { _, assistant, _ in assistant.pushRegistrations }
    }
    func setPushAnswer(ok: Bool, code: String) { act { _, assistant, _ in assistant.pushAnswer = (ok, code) } }
    fileprivate func room(of socket: WorldSocket) -> RelayRoom { socket.second ? secondRoom : room }
}

final class WorldSocket: RelaySocket, @unchecked Sendable {
    private let world: TestWorld
    let deliver: @Sendable (SocketEvent) -> Bool
    /// (Engine-sync slice) a connection to the world's second relay.
    let second: Bool
    /// Only on the world's queue.
    var client: Int?
    /// Only on the world's queue: frames the relay has for the phone that
    /// the phone has not let the socket read yet, and whether it said so.
    private var pending: [String] = []
    private var parked = false
    private let lock = NSLock()
    private var closed = false

    init(world: TestWorld, second: Bool = false, deliver: @escaping @Sendable (SocketEvent) -> Bool) {
        self.world = world
        self.second = second
        self.deliver = deliver
    }

    /// On the world's queue: a frame from the relay. Handed over at once
    /// unless the owner said "no more"; then it waits here, as it would in
    /// the system's buffers.
    func push(_ frame: String) {
        pending.append(frame)
        drain()
    }

    var heldBack: Int { pending.count }

    private func drain() {
        while !parked, !pending.isEmpty {
            let frame = pending.removeFirst()
            world.countFrame(frame)
            if !deliver(.text(Array(frame.utf8))) { parked = true }
        }
    }

    func resume() {
        world.onQueue { [self] in
            parked = false
            drain()
        }
    }

    private var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }

    func send(_ frame: String) {
        guard !isClosed else { return }
        world.send(frame, from: self)
    }

    func ping() {
        guard !isClosed else { return }
        _ = deliver(.pong)
    }

    func close() {
        lock.lock()
        let already = closed
        closed = true
        lock.unlock()
        if !already { world.close(self) }
    }

    /// The connection broke under the app.
    func broken() {
        close()
        _ = deliver(.closed)
    }
}

struct WorldSocketFactory: RelaySocketFactory {
    let world: TestWorld

    func open(_ address: RelayAddress, deliver: @escaping @Sendable (SocketEvent) -> Bool) -> RelaySocket {
        if let hand = world.hand, address.port == HandRelay.port {
            return hand.open(deliver)
        }
        let socket = WorldSocket(world: world, second: address.port == TestWorld.secondPort, deliver: deliver)
        world.open(socket)
        return socket
    }
}

/// A second relay of a pairing, which the test answers by hand. The
/// assistant is not there: it is one more relay of the phone's, which
/// keeps what the phone sent it and says only what the test makes it say
/// (and "that was everything stored" to a subscription, so that it is not
/// given up as a relay that serves nothing).
final class HandRelay: @unchecked Sendable {
    static let port = 7448
    static let address = "ws://127.0.0.1:\(port)"

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "hand-relay")
    private var sockets: [HandSocket] = []
    private var frames: [String] = []
    private var accepting = true

    /// Whether the relay says OK to what the phone publishes (it does,
    /// until the test takes the answers into its own hands).
    var acceptsPublishes: Bool {
        get { lock.lock(); defer { lock.unlock() }; return accepting }
        set { lock.lock(); accepting = newValue; lock.unlock() }
    }

    /// Returns when everything the relay was made to say so far has been
    /// handed to the phone's host (it is in the host's queue, ahead of
    /// whatever any relay says afterwards).
    func settle() { queue.sync {} }

    /// Everything the phone sent this relay, over all its connections.
    var sent: [String] { lock.lock(); defer { lock.unlock() }; return frames }
    /// The events the phone published here (`["EVENT",{…}]`), as often as it did.
    var events: [String] { sent.filter { $0.hasPrefix(#"["EVENT""#) } }
    /// The phone's answers to a request to authenticate (`["AUTH",{…}]`).
    var authentications: [String] { sent.filter { $0.hasPrefix(#"["AUTH""#) } }
    var connections: Int { lock.lock(); defer { lock.unlock() }; return sockets.filter { !$0.isClosed }.count }

    /// The id of the event in an `["EVENT",{…}]` or `["AUTH",{…}]` frame.
    static func eventID(in frame: String) throws -> String {
        guard let start = frame.firstIndex(of: "{") else { throw TestFailure.injected }
        return try NostrEvent(json: String(frame[start...].dropLast()), maximumBytes: 70_000).id
    }

    /// The relay says something to the phone, on the connection it has.
    func say(_ frame: String) {
        lock.lock()
        let socket = sockets.last { !$0.isClosed }
        lock.unlock()
        queue.async { if let socket, !socket.isClosed { _ = socket.deliver(.text(Array(frame.utf8))) } }
    }

    fileprivate func open(_ deliver: @escaping @Sendable (SocketEvent) -> Bool) -> RelaySocket {
        let socket = HandSocket(relay: self, deliver: deliver)
        lock.lock()
        sockets.append(socket)
        lock.unlock()
        queue.async { _ = deliver(.opened) }
        return socket
    }

    fileprivate func received(_ frame: String, on socket: HandSocket) {
        lock.lock()
        frames.append(frame)
        let accepts = accepting
        lock.unlock()
        var answer: String?
        if frame.hasPrefix(#"["REQ""#) {
            answer = #"["EOSE","briglia"]"#
        } else if frame.hasPrefix(#"["EVENT""#), accepts, let id = try? HandRelay.eventID(in: frame) {
            answer = #"["OK","\#(id)",true,""]"#
        }
        guard let answer else { return }
        queue.async { if !socket.isClosed { _ = socket.deliver(.text(Array(answer.utf8))) } }
    }

    fileprivate func pong(_ socket: HandSocket) {
        queue.async { if !socket.isClosed { _ = socket.deliver(.pong) } }
    }
}

final class HandSocket: RelaySocket, @unchecked Sendable {
    private let relay: HandRelay
    let deliver: @Sendable (SocketEvent) -> Bool
    private let lock = NSLock()
    private var closed = false

    init(relay: HandRelay, deliver: @escaping @Sendable (SocketEvent) -> Bool) {
        self.relay = relay
        self.deliver = deliver
    }

    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return closed }
    func send(_ frame: String) { if !isClosed { relay.received(frame, on: self) } }
    func ping() { if !isClosed { relay.pong(self) } }
    func close() { lock.lock(); closed = true; lock.unlock() }
    func resume() {}
}

/// Sockets a test of the relay hub opens and answers by hand.
final class ScriptedFactory: RelaySocketFactory, @unchecked Sendable {
    final class Socket: RelaySocket {
        var sent: [String] = []
        var pings = 0
        var closed = false
        var resumes = 0
        func send(_ frame: String) { sent.append(frame) }
        func ping() { pings += 1 }
        func close() { closed = true }
        func resume() { resumes += 1 }
    }

    var sockets: [Socket] = []

    func open(_ address: RelayAddress, deliver: @escaping @Sendable (SocketEvent) -> Bool) -> RelaySocket {
        let socket = Socket()
        sockets.append(socket)
        return socket
    }
}

/// A phone: its stores (which outlive a host, as a phone's disk outlives
/// the app) and the host that is running on them.
final class TestPhone {
    let world: TestWorld
    let keys = MemoryKeyStore()
    let disk = MemoryDisk()
    let chat: FaultyChatStore
    let directory: URL
    /// The link's file is a real file in `directory` (and not `disk`).
    let realFiles: Bool
    private(set) var recorder = Recorder()
    private(set) var host: PhoneHost

    /// The link's files as the test makes them for this phone's
    /// directory (real files with a fault of the test's own), if it does.
    private let customFiles: ((URL) -> any PhoneLinkFiles)?
    /// What "forget" does to the chat on this phone (`Retention`'s value
    /// unless the test is about the other one).
    private let forgetErasesChat: Bool
    #if OLDCODE
    typealias FileConfiguration = Never
    #endif
    /// (Fifth slice) where this phone's files come from and go to: the
    /// same vault and ledger across a restart.
    let blobs: FileConfiguration?

    init(
        world: TestWorld, realFiles: Bool = false, files: ((URL) -> any PhoneLinkFiles)? = nil,
        forgetErasesChat: Bool = Retention.forgetErasesChat, blobs: FileConfiguration? = nil
    ) {
        self.world = world
        self.blobs = blobs
        self.forgetErasesChat = forgetErasesChat
        self.realFiles = realFiles || files != nil
        customFiles = files
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("briglia-tests-\(UUID().uuidString)", isDirectory: true)
        try? DurableFile.prepareDirectory(directory)
        chat = FaultyChatStore(inner: SQLiteChatStore(url: directory.appendingPathComponent("chat.sqlite")))
        host = TestPhone.makeHost(
            world: world, keys: keys, disk: disk, chat: chat, recorder: recorder, directory: self.realFiles ? directory : nil, files: files,
            forgetErasesChat: forgetErasesChat, blobs: blobs)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func makeHost(
        world: TestWorld, keys: MemoryKeyStore, disk: MemoryDisk, chat: FaultyChatStore, recorder: Recorder, directory: URL?,
        files: ((URL) -> any PhoneLinkFiles)?, forgetErasesChat: Bool, blobs: FileConfiguration? = nil
    ) -> PhoneHost {
        var configuration = PhoneHost.Configuration()
        #if !OLDCODE
        if let blobs { configuration.files = blobs }
        #endif
        configuration.deviceName = "Test iPhone"
        configuration.runsTicker = false
        configuration.forgetErasesChat = forgetErasesChat
        let storage: any PhoneLinkFiles = directory.map { files?($0) ?? FileLinkStorage(directory: $0) } ?? MemoryLinkStorage(disk: disk)
        return PhoneHost(
            keys: keys, storage: storage, chat: chat, factory: world.factory, clock: world.clock,
            configuration: configuration
        ) { [recorder] update in recorder.take(update) }
    }

    private func makeHost() -> PhoneHost {
        TestPhone.makeHost(
            world: world, keys: keys, disk: disk, chat: chat, recorder: recorder, directory: realFiles ? directory : nil, files: customFiles,
            forgetErasesChat: forgetErasesChat, blobs: blobs)
    }

    /// The app ends and starts again on the same disk.
    func restart() async {
        await host.stop()
        recorder = Recorder()
        host = makeHost()
        await host.start()
    }

    /// The app ends without a word (as when the system ends it), and
    /// another process state takes its place.
    func replaceHostWithoutStarting() async {
        await host.stop()
        recorder = Recorder()
        host = makeHost()
    }

    /// The interface's side on this phone's host: what the host reports
    /// reaches it when the test lets it (`hop.run`), in the order the test
    /// chooses.
    func front(_ hop: ManualHop) -> ChatFront {
        let current = host
        let recorder = self.recorder
        return ChatFront(hop: { work in hop.add(work) }) { report in
            recorder.forward(to: report)
            return current
        }
    }

    var rows: [ChatRow] { get async { await host.currentRows() } }
    /// What the phone keeps of the assistant on the screen (rows of
    /// pairings that ended), as the host last reported it.
    var shelf: ChatShelf? { recorder.shelf }
    var kept: [ChatRow] { recorder.shelf?.rows ?? [] }
    var snapshot: PhoneHost.Snapshot { get async { await host.snapshot() } }

    /// Time passes for the phone and the assistant.
    func pass(seconds: Double) async {
        world.clock.advance(seconds: seconds)
        await host.tick()
        world.tickAssistants()
        await host.tick()
    }
}

extension XCTestCase {
    /// Waits until the condition holds, looking every few milliseconds.
    func until(
        _ what: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line,
        _ condition: () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("did not happen in \(timeout) s: \(what)", file: file, line: line)
    }

    /// Lets everything that is on its way arrive, then says whether the
    /// condition held the whole time (for "this must not happen").
    func never(
        _ what: String, during: TimeInterval = 0.3, file: StaticString = #filePath, line: UInt = #line,
        _ condition: () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(during)
        while Date() < deadline {
            if await condition() {
                XCTFail("happened: \(what)", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}

/// The way to the interface's thread, by hand: what was sent there waits
/// until the test runs it, all of it in order or one piece chosen by the test.
final class ManualHop: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [@Sendable () -> Void] = []

    func add(_ work: @escaping @Sendable () -> Void) {
        lock.lock()
        waiting.append(work)
        lock.unlock()
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return waiting.count }

    /// Runs everything that waits, in order (and what that adds).
    func run() {
        while true {
            lock.lock()
            guard !waiting.isEmpty else {
                lock.unlock()
                return
            }
            let next = waiting.removeFirst()
            lock.unlock()
            next()
        }
    }

    /// Takes out the piece at `index`, to be run later by the test.
    func take(_ index: Int) -> @Sendable () -> Void {
        lock.lock()
        defer { lock.unlock() }
        return waiting.remove(at: index)
    }
}
