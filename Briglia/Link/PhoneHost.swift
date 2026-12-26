import BrigliaLink
import Foundation
import os

/// The phone's end of the link, as the app runs it: BrigliaLink's
/// `PhoneLink` (the protocol's state machine), the relay connections
/// (`RelayHub`), the device key, the link's file and the chat on the phone.
///
/// It follows the rules the CLI's phone simulator set for "what the iOS
/// app's host must do" (Briglia CLI, `PhoneSimulator`; plan §25 and §26):
///
/// - **One owner.** Everything that touches the link runs on this actor,
///   one step at a time; what the relays deliver is taken in order. The
///   relay hub has no thread of its own, so ending it is immediate.
/// - **Sessions.** A paired link that is neither reconciled nor opening a
///   session, with a relay reachable, gets `beginSession` (at most once per
///   `sessionSpacing`). When every connection is gone the link is told:
///   when the relays went (`handle`), and just as much when the host ended
///   the hub itself (`retire`, the one place a hub ends: the chat stopped
///   being readable, the storage did, a pairing ended, a new one begins,
///   the host stops). A hub that ends takes the link's session with it,
///   so the next hub starts with a new session, never with the old one.
/// - **Erasing first, and by itself.** What the link says must be erased is
///   erased durably before `erased` is called, whatever the phase, with or
///   without a relay, and tried again after a failure. Erasing a chat is
///   the chat's rows and what an interrupted write of the link's file left
///   beside it; what still waited at the relays is withdrawn before
///   (when the pairing ends, or when the session that brings a wipe opens).
/// - **The link's state, not only its effects.** After every operation the
///   host compares what it believes with what the link says (`reconcile`):
///   a pairing that ended is withdrawn from the relays and reported with or
///   without an `.unpaired` effect.
/// - **No pairing known, no transport.** While the device key or the link's
///   file cannot be read (`indeterminate`) there are no relay connections at
///   all, nothing is stored or erased, and what the link said before is void.
/// - **Stored, then acknowledged.** Entries other than update replies
///   are stored under their stream number before acknowledgement. A failed
///   write or classification restarts the link so the entry comes again.
/// - **A key per pairing**, saved before the pairing request leaves. The
///   chat is kept **per assistant identity** (owner decision, see
///   `Retention`): a pairing with an assistant the phone has no chat of
///   starts empty; with one it has a chat of, that chat stays above and
///   the new pairing's chat goes on below it; a pairing that ends leaves
///   its chat readable; only `.erase` from the link (a wipe, "remove and
///   erase"), and the user's own "delete this chat", erase one.
/// - **A request to be paired can be ended by the computer too.** The
///   computer takes a request before the phone has the answer; when that
///   answer is lost it has a phone that is still asking, and it can remove
///   it. The link takes that farewell while the phone still asks, and the
///   host says so (`Snapshot.removedWhilePairing`: the screen leaves
///   "connecting…" with the reason). After the app was ended with the
///   request unanswered, the link's file still names the assistant and
///   asks for nothing (`leftover`): the host keeps listening under that
///   request's device key, at the relays the file names, for as long as
///   the phone keeps a chat of that assistant (the one thing such a
///   farewell can still change here: "remove and erase" erases it).
/// - **A host is used once.** After `stop` it refuses everything and is
///   not started again (the app's host lives as long as the app; a test
///   that "restarts the app" makes a new host on the same stores).
///
/// What the app adds to the simulator's rules is the user's own side of the
/// chat, and the order between the chat and the link's file:
///
/// - **A text is a row first.** A `draft` under an item id the host chose,
///   then the link's file (`queued`), then what the assistant said of it.
/// - **The row says what became of its item before the link's file lets
///   the item go.** The link's storage is wrapped (`CustodyStorage`): a save
///   that would drop an answered item first writes the row's terminal
///   state, and is refused when that cannot be written. So "not in the
///   link's file" never has to be interpreted: a row that is `draft` and
///   not in the file never was in it.
/// - **Nothing is handed to the link except by the user's own action in
///   this run.** A start settles rows from the link's file (`settleRows`)
///   and composes nothing: a draft the file does not hold is shown as not
///   sent, and a `queued` row the file does not hold is shown as not
///   known. Neither is sent again by itself.
/// - **No transport while the chat cannot be read.** With a pairing and a
///   chat that is not loaded and settled there is no relay hub: no session,
///   no outcome and no entry can arrive before the rows were recovered.
/// - **Work names the chat it is for** (`ChatScope`: the assistant, the
///   pairing's device key, the wipe generation), and is refused when that
///   is not the chat of this moment.
/// - **A text is at the relays only while a session is open** (`withhold`):
///   the assistant says what it did with a text once, and the link does
///   not use an answer that comes while no session is open.
/// - **The relays are read as fast as the host takes** (`ReadingGate`), and
///   written a few wraps at a time (`RelayHub.turn`).
actor PhoneHost {
    struct Configuration: Sendable {
        var slot: LinkSlot = .legacy
        var assistantDiscovery = false
        var deviceName = "iPhone"
        var app = "briglia-ios"
        var platform = "ios"
        var tickMilliseconds: Int64 = 1_000
        /// At most one session opened by the host in this many seconds.
        var sessionSpacing: Int64 = 5
        var timing = RelayHub.Timing()
        /// After a failed erase, or storage that could not be read, the
        /// next try waits this long: one entry per failure in a row, the
        /// last one for ever.
        var retryMilliseconds: [Int64] = [1_000, 5_000, 15_000, 60_000]
        /// The app runs a ticker; the tests move time themselves.
        var runsTicker = true
        /// What "Forget this assistant" does to the chat: `Retention`'s
        /// to say (the tests look at both values).
        var forgetErasesChat = Retention.forgetErasesChat
        /// (Fifth slice) where files come from and go to. The default
        /// reaches no host at all (no endpoint, no host: the CLI's lesson of
        /// 2026-11-23); only the app's live link sets the production one
        /// (`LiveLink`), the tests and the laboratory
        /// the loopback seam.
        var files = FileConfiguration(blossom: BlossomClient(endpoint: { _ in nil }), hosts: [], vault: MemoryFileVault())
        /// (Engine-sync slice, the CLI's S11) the push address registered with
        /// the assistant at the start. None by default, and none in the app's
        /// live link (its real one comes later, `setPushToken`, push slice).
        /// Tests and the laboratory set a made-up one.
        var pushToken: PushToken?
        /// Where the notification routes of this phone are; none: every
        /// registration is the general one.
        var pushRoutes: PushRoutes?
    }

    /// Why an operation of the user was not done. Nothing was written.
    enum Refusal: Error, Equatable {
        /// The device key or the link's file cannot be read right now.
        case unreadable
        /// There is no pairing, an erase is owed first, the chat is not
        /// read yet, or the work was for another chat than this one.
        case notReady
        /// The chat could not be written.
        case storage
        /// (Fifth slice) a file over 50 MB (or empty).
        case tooLarge
        /// A file has to be uploaded and there is no connection.
        case offline
        /// Not a pairing code.
        case code
        /// A pairing code that names a relay this build may not dial.
        case relay
        /// A pairing code whose time is over.
        case expired
        /// The phone is paired already (one assistant at a time for now).
        case paired
        /// The device key could not be saved.
        case key
        /// The user gave the pairing up before the host got to its code
        /// (he closed the screen it was read on): nothing was saved,
        /// nothing was transmitted.
        case withdrawn
    }

    /// What "forget this assistant" came to.
    enum Forgetting: Sendable, Equatable {
        case ended
        /// Confirmed: the file is as it was, and so is the pairing.
        case unchanged
        /// Not known yet; the link's state at the next reading is the answer.
        case undetermined
        case unreadable
    }

    struct Snapshot: Sendable, Equatable {
        var phase: PhoneLink.Phase = .idle
        var reconciled = false
        var opening = false
        var mustErase = false
        var relaysUp = 0
        var relays: [RelayHub.RelayStatus] = []
        var assistant: String?
        var assistantName = ""
        var device: String?
        /// The key or the link's file cannot be read: the other fields of
        /// the link are what memory held before, not what is so.
        var indeterminate = false
        /// The same, after several attempts.
        var unreadable = false
        /// The chat of this moment; nil when there is none, or when it is
        /// not known (`indeterminate`).
        var scope: ChatScope?
        /// The assistants the phone keeps a chat of after a pairing with
        /// them ended, the most recent first (empty while not known).
        var known: [KnownChat] = []
        /// (The host of a computer's first assistant) see `noteConnected`.
        /// Nil: not known now.
        var connectedAssistants: Set<String>?
        /// A pairing is being made: when its code stops working (seconds).
        var pairingExpires: Int64?
        /// The computer removed this phone while it was still asking to
        /// be paired (the computer had taken the request; its answer never
        /// reached the phone), in this run: the name of that assistant,
        /// which may be empty. Until the user has seen it
        /// (`acknowledgeRemoval`) or a new pairing begins.
        var removedWhilePairing: String?
        /// Assistants whose chat the user asked to delete, of which it is
        /// not known yet whether the request is on the disk (its write
        /// reported a failure and the list cannot be read). Their chat is
        /// held back meanwhile, and the request is written again when the
        /// list can be read.
        var unsettledDeletions: [String] = []
        var unanswered = 0
        var storedThrough: Int64 = 0
        var sessions = 0
        var waitingPublishes = 0
        var counted: [String: Int] = [:]
        var chatLoaded = false
        /// How often reading from the relays was stopped until the host
        /// had taken what waited, and the most frames that ever waited.
        var readingPauses = 0
        var mostFramesWaiting = 0
        /// Saves of the link's file refused because the chat could not
        /// take what they were about to let go.
        var custodyRefusals = 0
        /// Publishes withdrawn from the relays (a pairing ended, a wipe).
        var withdrawn = 0
        var peakInFlight = 0
        /// Settings, Status and Stop (`RemoteDesk`): what was asked of the
        /// computer in the chat of this moment and what came of it. Empty
        /// while the chat is not known.
        var remote = RemoteDesk.Report()
        /// (Fifth slice) the rows (local ids) of files of the chat of this
        /// moment still being fetched, and how many files this run kept or
        /// gave up (a change the screens look at again).
        var filesReceiving: [String] = []
        var filesSettled = 0
        /// (Round 2, RR2) of those, the ones whose bytes could not be kept
        /// durably yet (tried again; shown as "not saved yet").
        var filesUnsaved: [String] = []
        /// (Round 3, R3-1) DELETEs of uploads in flight, and the ledger
        /// writes they needed that failed (tried again, without a DELETE).
        var uploadsDeleting = 0
        var uploadRecordsUnsaved = 0
        /// (Engine-sync slice, the CLI's S11) relay sets the assistant
        /// announced and the link adopted in this run (the connections
        /// followed each); the presence said in the session of this moment
        /// (nil: none said in it yet); the push registration of this run.
        var relaysAdopted = 0
        var presenceSaid: String?
        var push = "none"
    }

    /// The chat as the interface shows it.
    struct ChatReport: Sendable, Equatable {
        var scope: ChatScope?
        var rows: [ChatRow] = []
        /// Item ids of outgoing rows for which a relay said `OK` to a wrap
        /// of every part, in this run. Evidence for "sent"; an open
        /// connection is none.
        var relayed: Set<String> = []
        /// What the phone keeps of the assistant on the screen beside the
        /// chat of this pairing: the rows of pairings that ended.
        var shelf: ChatShelf?
    }

    enum Update: Sendable {
        /// The state, and the whole chat when it changed: one report, so
        /// the interface never has the rows of one chat beside the state
        /// of another.
        case state(Snapshot, chat: ChatReport?)
        /// For the debug log. Never a key, a secret or a text of the chat.
        case problem(String)
        /// The host was stopped: it reports nothing more, takes nothing
        /// more, and what the interface holds for it is void. Last.
        case ended
    }

    private struct Inbound: Sendable {
        enum Event: Sendable {
            case socket(SocketEvent)
            /// The hub's turn to make one wrap.
            case turn
        }

        let hub: Int
        let line: Int
        let serial: Int
        let event: Event
    }

    private let keys: any PhoneKeyStore
    private let files: any PhoneLinkFiles
    private let chat: any ChatStore
    private let factory: any RelaySocketFactory
    private let clock: any LinkClock
    private let configuration: Configuration
    private let report: @Sendable (Update) -> Void

    /// The chat in memory, and the order between it and the link's file.
    private let book: ChatBook
    private let custody: LinkCustody

    private var key: LinkSecretKey
    private var machine: PhoneLink
    private var intake = LinkIntake()
    private var entropy = SystemEntropy()

    private var hub: RelayHub?
    private var hubNumber = 0
    /// (Engine-sync slice, Codex round 1, R1) the relays the hub of this
    /// moment dials, in their canonical form (scheme, host, port, path): what
    /// `transport` compares with the set the link's file names.
    private var hubRelays: Set<String>?
    private let inbound: AsyncStream<Inbound>
    private let inboundSink: AsyncStream<Inbound>.Continuation
    /// Frames the relays delivered and the host has not taken.
    private let reading = ReadingGate()
    /// A turn for the hub is in the queue already.
    private var turnPosted = false
    private var pump: Task<Void, Never>?
    private var ticker: Task<Void, Never>?

    private var relaysUp = 0
    private var sessions = 0
    private var lastSessionAt: LinkTime?
    /// The assistant of the pairing, while there is one.
    private var paired: LinkPublicKey?
    /// Also checked on launch in case the app ended just after the
    /// link saved a plain removal or forget.
    private var clearedUpdateDevice: String?
    private var counted: [String: Int] = [:]
    /// The pairing ended: the connections close when nothing waits, or at
    /// this time.
    private var closeAt: LinkTime?
    private var hasKey = false
    private var keyRead = false
    private var eraseFailures = 0
    private var eraseNotBefore: LinkTime?
    private var deleteFailures = 0
    private var deleteNotBefore: LinkTime?
    private var readFailures = 0
    private var readNotBefore: LinkTime?
    private var stopped = false
    /// What an interrupted write may have left beside the link's file has
    /// not been removed yet.
    private var sweepOwed = true
    private var sweepReported = false
    private var dialReported = false
    private var withdrawn = 0
    private var peakInFlight = 0

    /// The chat was read (or the link started from its file) and the rows
    /// have not been compared with the link's file yet (`settleRows`).
    private var rowsUnsettled = false
    /// What is kept of the assistant on the screen (`refreshShelf`), and
    /// whether it must be read again.
    private var shelf: ChatShelf?
    private var shelfStale = true
    private var shelfChanged = false
    private var known: [KnownChat] = []
    /// See `noteConnected`, and the pairing they were read for.
    private var connectedAssistants: (device: LinkPublicKey, ids: Set<String>)?
    /// The assistant the user chose to look at, when it is not the one of
    /// the pairing.
    private var viewing: String?
    /// Whether the user's own requests to delete a chat are all done
    /// (nil: not read from the store yet).
    private var deletionsOwed: Bool?
    /// The assistants whose chat the user asked to delete and that is not
    /// erased yet, as the store said last. Such a chat is not the live
    /// chat any more: it is not read, so nothing is stored, sent or
    /// acknowledged into it until the erase is done (`loadChat`).
    private var owedDeletions: [String] = []
    /// The user's requests to delete a chat whose record is not known to
    /// be on the disk (`deleteChat`): kept here and written again
    /// (`serviceDeletions`). Their chats are held back like the others.
    private var wanted: [String] = []
    /// Rows the phone kept of an assistant from before a wipe it did not
    /// see (it was not paired then) are never shown and are erased. The
    /// duty is the chat store's (`ChatStore.owePurge`): it outlives the
    /// pairing that found it and the app. Here: whether any is owed (nil:
    /// not read from the store yet), what the store said last, and the
    /// pairing whose generation was already handed to the store in this run.
    private var purgesOwed: Bool?
    private var purging: [Purge] = []
    private var purgeNoted: ChatScope?
    private var purgeFailures = 0
    private var purgeNotBefore: LinkTime?
    /// When the code of the pairing being made stops working.
    private var pairingExpires: Int64?
    /// A request to be paired that the user gave up (its device key),
    /// whose end is not known to be saved yet: given up again until it is
    /// (`serviceGiveUp`), with the usual wait after each failure, and with
    /// no connection meanwhile (`transport`), so that it cannot be
    /// answered and become a pairing while it waits. Memory only: after
    /// a restart the request is on the screen again ("connecting…"), and
    /// the user closes it there (limit 44).
    private var givingUp: String?
    private var giveUpFailures = 0
    private var giveUpNotBefore: LinkTime?
    private var givingUpNow = false
    /// See `Snapshot.removedWhilePairing`.
    private var removedRequest: String?
    /// A farewell for a request that was left over could not be taken
    /// (the link's file could not be written): the relays are asked again
    /// after a wait, one step longer per failure in a row.
    private var leftoverFailures = 0
    private var leftoverNotBefore: LinkTime?
    /// Per item id: the numbers of its parts the link transmitted in this
    /// run, and those of them a relay said `OK` to.
    private var parts: [String: Set<String>] = [:]
    private var relayOK: [String: Set<String>] = [:]
    private var lastSnapshot: Snapshot?
    /// Settings, Status and Stop: the requests of the chat of this moment.
    private var desk = RemoteDesk()
    private var enrollment: Enrollment?
    private weak var reservedDevice: Reservation?
    private var lastOutstanding: Int?
    /// An unconfirmed change was asked about again on this connection.
    private var askedAgain = false
    private var sessionPairing: Int64?
    private var confirmedChat: AssistantJournal.Owner?
    private var forgetBinding = UUID()
    private var unresolvedFarewell: String?
    /// The link was reconciled at the last look (`serviceDesk`): a session
    /// that opens since is a reason to read `state` again.
    private var wasReconciled = false

    // MARK: Files (fifth slice)

    /// A file of the assistant's stream, stored as a row and not yet kept:
    /// fetched, checked, decrypted and kept before it is acknowledged (S10).
    private struct Receiving {
        var scope: ChatScope
        var localID: String
        var description: DirectMessage.FileDescription
        /// The relay fallback's content (base64 of the stored bytes).
        var inline: String?
        /// When the computer sent it (its uploads are deleted 72 hours on).
        var sentAt: Int64
        /// (Round 1, R1) the position below the whole entry: the number of
        /// the entry shown before it. The entry's own number is its LAST
        /// part's; holding at "number - 1" would stop the acknowledgement
        /// inside the parts of a file sent in several, and after a restart
        /// the link would bring only its last part.
        var holdAt: Int64
        var failures = 0
        var notBefore: LinkTime?
        var inFlight = false
        /// (Round 2, RR1) this record's own identity: a fetch answers only the
        /// record that started it, never a later one under the same key.
        var token = UUID()
        /// (Round 2, RR2) the file's name is in the vault but its durability
        /// is not established (its folder's flush failed): only `settle` is
        /// tried again, not the fetch.
        var settleOnly = false
    }
    /// (Round 1, R3) a file being received is of one chat: its number alone
    /// is not enough (a new pairing numbers its stream from the start).
    private struct ReceiveKey: Hashable {
        var scope: ChatScope
        var number: Int64
    }
    /// Memory only: the link's position is the durable record (a file not
    /// acknowledged is shown again after a restart).
    private var receiving: [ReceiveKey: Receiving] = [:]
    /// (Round 1, R2) a position that could not be written (the link's file
    /// did not take it): tried again at every tick until it is written.
    private var acknowledgementOwed = false
    private var updateReply: ReceiveKey?
    /// (Round 2, RR2) rows whose file was fetched and checked but could not
    /// be kept durably (a vault write or a folder flush failed): not
    /// acknowledged, tried again on a backoff, and shown as "not saved yet".
    private var filesUnsaved: Set<String> = []
    /// The highest entry number stored in this run, and the chat it is of.
    private var shownThrough: Int64 = 0
    private var shownScope: ChatScope?
    /// Fetches of an earlier chat or run answer into nothing.
    private var fetchGeneration = 0
    private var filesSettled = 0
    /// (Round 1, R6) items whose uploads may still be on their way (a PUT
    /// that may still commit): the cleanup leaves their records alone.
    private var uploadingItems: Set<String> = []
    /// (Engine-sync slice, the CLI's S11) relay sets adopted in this run.
    private var relaysAdopted = 0
    /// Whether the app is in front (`active`) or behind (`background`), as
    /// the computer should know it; nil until the app said either.
    private var presenceWanted: String?
    private var push = PushRegistration()
    /// The computer's wipe the registration is from.
    private var pushWipe: Int64 = 0
    private var pushToken: PushToken?
    private var routeDiscovery = PushRouteDiscovery()

    init(
        keys: any PhoneKeyStore, storage: any PhoneLinkFiles, chat: any ChatStore, factory: any RelaySocketFactory,
        clock: any LinkClock = SystemLinkClock(), configuration: Configuration = Configuration(),
        report: @escaping @Sendable (Update) -> Void
    ) {
        self.keys = keys
        self.files = storage
        self.chat = chat
        self.factory = factory
        self.clock = clock
        self.configuration = configuration
        self.report = report
        let book = ChatBook(store: chat)
        let custody = LinkCustody(book: book, clock: clock)
        self.book = book
        self.custody = custody
        (inbound, inboundSink) = AsyncStream<Inbound>.makeStream()
        // Replaced by the stored key at `start`, or by a new one at `pair`.
        var entropy = SystemEntropy()
        let key = LinkSecretKey.generate(entropy: &entropy)
        self.key = key
        machine = PhoneLink(device: key.publicKey, storage: CustodyStorage(files: storage, custody: custody))
        pushToken = configuration.pushToken
    }

    deinit {
        inboundSink.finish()
    }

    /// Every link this host drives has the chat's custody in front of its
    /// file: there is no other way to make one.
    private func link(for device: LinkPublicKey) -> PhoneLink {
        PhoneLink(device: device, storage: CustodyStorage(files: files, custody: custody))
    }

    // MARK: The app's life

    /// The app starts: the key, the link's file, the chat, the connections,
    /// what must be erased. On a host that is running this is a start all
    /// the same: the relay hub it had ends first.
    func start() {
        guard !stopped else { return }
        retire()
        if pump == nil {
            let stream = inbound
            pump = Task { [weak self] in
                for await item in stream { await self?.take(item) }
            }
        }
        if ticker == nil, configuration.runsTicker {
            let pause = UInt64(max(configuration.tickMilliseconds, 10)) * 1_000_000
            ticker = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: pause)
                    guard let self else { return }
                    await self.tick()
                }
            }
        }
        boot()
        publish()
    }

    /// The app ends (or the host is replaced): nothing more is done, now
    /// or later. Every call of the user is refused from here on, and
    /// `start` does nothing: the stream the relays' events come through
    /// ends with the task that read it.
    func stop() {
        guard !stopped else { return }
        stopped = true
        reservedDevice?.intent.cancel()
        closeOperations()
        fetchGeneration += 1
        ticker?.cancel()
        ticker = nil
        pump?.cancel()
        pump = nil
        retire()
        // The interface's side has a lifetime too: what it holds for this
        // host (a text held as not sent, a draft, an answer on its way)
        // ends here, whatever arrives there afterwards.
        report(.ended)
    }

    /// Upload and deletion tasks can still write their ledger outside
    /// the actor. A replacement host must not race those writers.
    func stopForReopen() -> Bool {
        guard uploadingItems.isEmpty, deletingUploads.isEmpty else { return false }
        stop()
        return true
    }

    private func boot() {
        reservedDevice?.intent.cancel()
        reservedDevice = nil
        closeOperations()
        desk.operations = AssistantDesk()
        // The link in memory is replaced below: no hub outlives it (when
        // this is a start, or the key is read again after it could not be,
        // there is none; this line is what makes that so in every case).
        retire()
        // A write of the link's file that was cut when the app ended last
        // time left a copy of the document beside it: removed first.
        sweepOwed = true
        sweep()
        switch keys.load() {
        case .value(let stored):
            key = stored
            hasKey = true
        case .absent:
            hasKey = false
        case .unreadable:
            keyRead = false
            // Whatever link was in memory is not used while its key cannot
            // be read: an unstarted one (`idle`) refuses every call.
            machine = link(for: key.publicKey)
            intake = LinkIntake()
            if readFailures == 0 { report(.problem("the device key cannot be read")) }
            postponeReading()
            return
        }
        keyRead = true
        custody.device = hasKey ? key.publicKey.hex : nil
        machine = link(for: key.publicKey)
        intake = LinkIntake()
        paired = nil
        shelfStale = true
        deletionsOwed = nil
        // (`owedDeletions` stays: it is what the chat's store said last,
        // and the store is not what is read again here.)
        purgesOwed = nil
        purgeNoted = nil
        pairingExpires = nil
        // A request that was left over is another one after a start: the
        // wait of the one before is not its.
        leftoverFailures = 0
        leftoverNotBefore = nil
        load()
    }

    /// Reads the link's file (again). One that cannot be read pauses the
    /// link; it is read again from `tick`.
    private func load() {
        confirmedChat = nil
        custody.call = .other
        let owed = machine.start()
        if let expected = configuration.slot.assistant,
           (machine.assistant != nil && machine.assistant != expected) || machine.chatsToErase.contains(where: { $0 != expected }) {
            // Recheck on every recovery, before running even an erase.
            machine = link(for: key.publicKey)
            keyRead = false
            postponeReading()
            return
        }
        guard machine.currentPhase != .paused else {
            if readFailures == 0 { report(.problem("the link's file cannot be read")) }
            postponeReading()
            return
        }
        readFailures = 0
        readNotBefore = nil
        if !machine.mustErase {
            eraseFailures = 0
            eraseNotBefore = nil
        }
        if machine.currentPhase == .paired, !hasKey {
            // The pairing is in the link's file and its key is gone: no
            // session could ever be reconciled with another key.
            report(.problem("the phone is paired and its device key is missing"))
        }
        // The rows are compared with the file again (`upkeep` does it,
        // now or as soon as the chat can be read), before any connection.
        rowsUnsettled = true
        run(owed)
        upkeep()
    }

    private func wait(afterFailures failures: Int) -> Int64 {
        let steps = configuration.retryMilliseconds
        return steps.isEmpty ? 1_000 : steps[min(max(failures, 1) - 1, steps.count - 1)]
    }

    private func postponeReading() {
        readFailures += 1
        readNotBefore = LinkTime(milliseconds: clock.now().milliseconds + wait(afterFailures: readFailures))
    }

    private func postponeErasing() {
        eraseFailures += 1
        eraseNotBefore = LinkTime(milliseconds: clock.now().milliseconds + wait(afterFailures: eraseFailures))
    }

    /// The key or the link's file could not be read: it is read again.
    private func recover(force: Bool = false) {
        guard !keyRead || machine.currentPhase == .paused else { return }
        if !force, let readNotBefore, readNotBefore > clock.now() { return }
        if keyRead { load() } else { boot() }
    }

    /// Removes what an interrupted write left beside the link's file.
    /// False: it could not be done (it is tried again as time passes, and
    /// an erase is not confirmed before it is done).
    @discardableResult
    private func sweep() -> Bool {
        do {
            try files.removeAbandonedWrites()
            sweepOwed = false
            sweepReported = false
            return true
        } catch {
            sweepOwed = true
            if !sweepReported { report(.problem("what an interrupted write left beside the link's file could not be removed")) }
            sweepReported = true
            return false
        }
    }

    // MARK: What the user does

    /// The chat of this moment: the assistant, the pairing (its device
    /// key) and the wipe generation the phone has applied. Nil when there
    /// is no pairing, or when it is not known.
    private var scope: ChatScope? {
        guard !indeterminate, let assistant = machine.assistant?.hex else { return nil }
        let phase = machine.currentPhase
        guard phase == .paired || phase == .pairing else { return nil }
        return ChatScope(assistant: assistant, device: key.publicKey.hex, wipe: machine.wipeGeneration)
    }

    /// The pairing code was read (scanned from the computer's screen, or
    /// pasted). Refused, before anything is saved or dialled, while the
    /// key or the link's file cannot be read.
    ///
    /// **Nothing is erased for a pairing.** The chats the phone keeps stay
    /// as they are: when the code is of an assistant the phone has a chat
    /// of, that chat is shown above the new pairing's; otherwise the new
    /// chat is empty and the others are not in it.
    ///
    /// `stillWanted`: whether the user still wants this pairing (the screen
    /// the code was read on is still there). Asked here, on the host's
    /// own queue, before anything is saved: a code whose screen was closed
    /// while it waited for the host makes no key and no request.
    ///
    /// Gives the device key (hex) of the request it made: its identity,
    /// by which that very request can be given up (`giveUp`).
    @discardableResult
    func pair(payload: String, stillWanted: @Sendable () -> Bool = { true }) throws -> String {
        guard !stopped else { throw Refusal.notReady }
        defer { publish() }
        guard stillWanted() else { throw Refusal.withdrawn }
        guard let offer = try? PairingOffer(payload: payload.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw Refusal.code }
        return try pair(offer: offer, reservation: nil)
    }

    private func pair(offer: PairingOffer, reservation: Reservation?) throws -> String {
        // A different offer must not rotate this slot's device key, even
        // while a previous request is still waiting for its answer.
        if let expected = configuration.slot.assistant, expected != offer.assistant { throw Refusal.code }
        guard admitted(offer.relays) != nil else { throw Refusal.relay }
        guard offer.expiresAt > clock.now().seconds else { throw Refusal.expired }
        guard !indeterminate else {
            upkeep()
            throw Refusal.unreadable
        }
        guard machine.currentPhase != .paired else { throw Refusal.paired }
        guard machine.currentPhase == .unpaired || machine.currentPhase == .pairing else { throw Refusal.notReady }
        // What an interrupted write left beside the link's file is of an
        // earlier pairing: it goes before a new one begins.
        guard sweep() else { throw Refusal.storage }
        // A key is one pairing: a new one, saved before anything leaves.
        if let reservation {
            guard eligible(reservation), reservation.assistant == offer.assistant else { throw Refusal.withdrawn }
        } else {
            reservedDevice?.intent.cancel()
        }
        reservedDevice = nil
        let fresh = reservation?.key ?? LinkSecretKey.generate(entropy: &entropy)
        do {
            try keys.save(fresh)
        } catch {
            // The save reported a failure and may have replaced the key all
            // the same. Which key is the phone's is not known until it is
            // read again: until then there is no link and no connection (a
            // pairing that was on its way under the key in memory must not
            // be completed under a key the next start would not find).
            keyRead = false
            readNotBefore = nil
            upkeep()
            throw Refusal.key
        }
        retire()
        key = fresh
        confirmedChat = nil
        hasKey = true
        keyRead = true
        custody.device = fresh.publicKey.hex
        machine = link(for: fresh.publicKey)
        intake = LinkIntake()
        paired = nil
        pairingExpires = nil
        // Another request, under another key: what an earlier one that
        // was left over waited for is not waited for by this one (should
        // its own save fail after it replaced the file, it is listened
        // for at once).
        leftoverFailures = 0
        leftoverNotBefore = nil
        custody.call = .other
        run(machine.start())
        if let reservation, !reservation.live {
            upkeep()
            throw Refusal.withdrawn
        }
        let effects: [PhoneEffect]
        do {
            effects = try machine.pair(
                with: offer, deviceName: configuration.deviceName, app: configuration.app, platform: configuration.platform,
                now: clock.now())
        } catch {
            upkeep()
            throw Refusal.storage
        }
        pairingExpires = offer.expiresAt
        // What was said about the request before this one is over.
        removedRequest = nil
        // The assistant of the new pairing is the one on the screen.
        viewing = nil
        shelfStale = true
        // The chat of the new pairing (an empty one) is read, and with it
        // the connections are opened, before the request is handed over.
        reconcile()
        loadChat()
        settleRows()
        transport()
        if let reservation, !reservation.live {
            giveUp(device: fresh.publicKey.hex)
            throw Refusal.withdrawn
        }
        run(effects)
        upkeep()
        return fresh.publicKey.hex
    }

    /// Gives up the request to be paired that was made under `device` (the
    /// key `pair` made for it), and no other: the user closed the screen
    /// it was made on. A pairing that was answered meanwhile is left alone
    /// (it is a pairing now, and is ended by "forget"); so is a request
    /// made since under another key.
    ///
    /// **Not one try.** The save that ends the request may fail; the
    /// request would then go on asking, and could become a pairing
    /// (Codex, round 3, RR3). So the give-up is kept until its outcome is
    /// known (`serviceGiveUp`): tried now, and again after a wait while it
    /// fails; meanwhile the request has no connection. While the key or
    /// the link's file cannot be read it is kept too, and looked at when
    /// they can be.
    func giveUp(device: String) {
        guard !stopped else { return }
        if keyRead, !indeterminate {
            guard hasKey, LinkText.same(key.publicKey.hex, device) else { return }
            guard machine.currentPhase == .pairing || leftover != nil else { return }
        }
        givingUp = device
        giveUpFailures = 0
        giveUpNotBefore = nil
        serviceGiveUp()
        upkeep()
        publish()
    }

    /// The give-up the user asked for (`giveUp`), until it is done. It is
    /// over when the request ended, when the key is another request's (a
    /// new pairing was asked for since), and when the request is a
    /// pairing already (it was answered before the give-up: a pairing is
    /// ended by "forget", never by closing a screen).
    private func serviceGiveUp() {
        guard let device = givingUp, !givingUpNow, keyRead, !indeterminate else { return }
        guard hasKey, LinkText.same(key.publicKey.hex, device), machine.currentPhase == .pairing || leftover != nil else {
            givingUp = nil
            giveUpFailures = 0
            giveUpNotBefore = nil
            return
        }
        if let giveUpNotBefore, giveUpNotBefore > clock.now() { return }
        givingUpNow = true
        let outcome = forget()
        givingUpNow = false
        if outcome == .ended {
            givingUp = nil
            giveUpFailures = 0
            giveUpNotBefore = nil
        } else {
            if giveUpFailures == 0 { report(.problem("a request to be paired that the user gave up could not be ended yet")) }
            giveUpFailures += 1
            giveUpNotBefore = LinkTime(milliseconds: clock.now().milliseconds + wait(afterFailures: giveUpFailures))
        }
    }

    /// The user sent a text. When this returns the text is a row of the
    /// chat (durably), and the row's state says how far it got: `queued`
    /// (the link has it and transmits it until the assistant answers),
    /// `draft` (not known yet whether the link's file took it: settled when
    /// the file can be read), or `refused` with the code `unsent` (the link
    /// could not save it; `retry` sends it). When it throws, nothing was
    /// handed to the link, and the row was not written or is shown as not
    /// sent when the chat can be read.
    ///
    /// `scope`: the chat the text was typed in. A text typed in one chat is
    /// never sent into another: not to another assistant, not into a later
    /// pairing with the same assistant, not after a wipe.
    ///
    /// `localID`: the id the interface gave the text (a UUID), which is the
    /// row's. A text asked again under an id that is in the chat is not
    /// added a second time: if its row says "not sent" it is sent (as
    /// `retry` would), otherwise nothing is done.
    @discardableResult
    func say(_ text: String, scope expected: ChatScope? = nil, localID: String? = nil) throws -> String {
        guard !stopped else { throw Refusal.notReady }
        defer { publish() }
        guard !indeterminate else {
            upkeep()
            throw Refusal.unreadable
        }
        guard machine.currentPhase == .paired, hasKey, !machine.mustErase, book.loaded, !rowsUnsettled, let scope, scope == book.scope,
              expected == nil || expected == scope else { throw Refusal.notReady }
        let localID = localID ?? UUID().uuidString
        if let known = book.rows.first(where: { $0.localID == localID }) {
            if known.direction == .outgoing, known.state == .refused, known.code == ChatRow.unsent {
                book.note(known.itemID, .draft, code: nil)
                submit(itemID: known.itemID, text: known.text)
                upkeep()
            }
            return localID
        }
        let itemID = LinkHex.encode(entropy.nextBytes(8))
        let row = ChatRow(
            localID: localID, scope: scope, direction: .outgoing, number: nil, itemID: itemID, role: "user", kind: .text, text: text,
            sentAt: clock.now().milliseconds, state: .draft, code: nil)
        do {
            try book.append(row)
        } catch {
            // A write that reported a failure may have been written (the
            // store promises nothing then): the chat is read back.
            switch chat.rows(of: scope.assistant) {
            case .value(let stored) where stored.contains(where: { $0.localID == row.localID }):
                // It is there: the text goes on as if the write had said so.
                book.adopt(row)
            case .value, .absent:
                throw Refusal.storage
            case .unreadable:
                // Not known. The user is told "not sent", and nothing is
                // handed to the link. The chat is read again before
                // anything else is stored or sent (and until then there is
                // no connection); if the row is there it is a draft the
                // link never had, which is shown as not sent (`settleRows`).
                book.distrust()
                upkeep()
                throw Refusal.storage
            }
        }
        submit(itemID: itemID, text: text)
        upkeep()
        return row.localID
    }

    // MARK: Files sent (fifth slice)

    /// The user sends files, with a caption or none. When this returns,
    /// each file is a row of the chat (and its bytes are kept to show it),
    /// as is the caption; the files are then sealed, uploaded (or put in the
    /// relays' fallback) and handed to the link, the caption last, naming it
    /// in `of` (S10: the computer joins them for 120 seconds). A file that
    /// no host takes and that is too large for the relays is "not sent"
    /// (`too_large_for_relays`).
    ///
    /// Such a file can't wait as a text does. Without a connection the whole
    /// batch is refused before anything is stored (`offline`).
    ///
    /// (Build 5) `trailing`: files sent after the caption and not named by
    /// it (a voice note recorded with files in the composer: the computer
    /// transcribes a voice note into a message of its own whatever it names,
    /// so it is handed last, after the files and their text). They are rows
    /// of the batch like the others (stored first, all or nothing).
    ///
    /// (Build 5, the shared outbox) `ids`: the rows' local ids, chosen by
    /// the caller (an item shared from another app is sent once: after a
    /// crash its rows are found by these ids). With ids whose
    /// rows are all in the chat already, nothing is stored or sent again
    /// and the ids are returned; with some of them only there, the batch is
    /// refused (`storage`: not known what was stored).
    ///
    /// `sends` false: what was in the composer when its assistant turned out
    /// to be deleted. It is stored as "not sent", also a text alone, and
    /// nothing of it leaves the phone.
    struct BatchIDs: Equatable, Sendable {
        var files: [String]
        var caption: String
        var trailing: [String]
    }

    @discardableResult
    func sendFiles(
        _ files: [OutgoingFile], caption: String?, scope expected: ChatScope? = nil, trailing: [OutgoingFile] = [], ids: BatchIDs? = nil,
        sends: Bool = true
    ) async throws -> [String] {
        let uploads = sends && (files + trailing).contains { $0.bytes.count + BlobCipher.tagBytes > BlossomClient.maximumInlineBytes }
        if uploads { await waitForRelay() }
        guard !stopped else { throw Refusal.notReady }
        defer { publish() }
        guard !indeterminate else {
            upkeep()
            throw Refusal.unreadable
        }
        guard machine.currentPhase == .paired, hasKey, !machine.mustErase, book.loaded, !rowsUnsettled, let scope, scope == book.scope,
              expected == nil || expected == scope, !files.isEmpty || !sends, files.count + trailing.count <= 11, files.count <= 10 else { throw Refusal.notReady }
        guard (files + trailing).allSatisfy({ $0.bytes.count <= BlossomClient.maximumFileBytes && !$0.bytes.isEmpty }) else { throw Refusal.tooLarge }
        let text = caption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let ids {
            // (Rows of another chat are not in the book: the scope is this chat's.)
            guard ids.files.count == files.count, ids.trailing.count == trailing.count else { throw Refusal.notReady }
            let all = ids.files + ids.trailing + (text.isEmpty ? [] : [ids.caption])
            let there = all.filter { id in book.rows.contains { $0.localID == id } }
            if there.count == all.count { return all }
            guard there.isEmpty else { throw Refusal.storage }
        }
        guard !uploads || relaysUp > 0 else { throw Refusal.offline }
        let captionID: String? = text.isEmpty ? nil : LinkHex.encode(entropy.nextBytes(8))
        var sending: [(itemID: String, file: OutgoingFile, sealed: BlobCipher.Sealed)] = []
        var trailingItems: Set<String> = []
        var localIDs: [String] = []
        // (Round 1, R7) every row of the batch (the files and the caption) is
        // stored before anything is handed over. One that cannot be: nothing
        // of the batch leaves, and the rows already stored say "not sent"
        // (they never were in the link's file). The interface keeps what the
        // user chose (`ChatFront.sendFiles`).
        // (Build 5, Codex round 1, finding 4) every row of the batch that was
        // stored, the caption's included (a trailing voice note is stored after it).
        var storedRows: [String] = []
        func abandon() -> Refusal {
            for itemID in storedRows { book.note(itemID, .refused, code: ChatRow.unsent) }
            return Refusal.storage
        }
        // One file's row (`of`: the caption it joins, nil for a trailing one).
        func store(_ file: OutgoingFile, localID: String, of: String?) throws -> String {
            let sealed = try BlobCipher.seal(file.bytes, entropy: &entropy)
            let itemID = LinkHex.encode(entropy.nextBytes(8))
            let row = ChatRow(
                localID: localID, scope: scope, direction: .outgoing, number: nil, itemID: itemID, role: "user", kind: .file,
                text: FileInfo(name: file.name, mime: file.mime, kind: file.fileClass.rawValue, size: Int64(file.bytes.count), of: of).encoded,
                sentAt: self.clock.now().milliseconds, state: .draft, code: nil)
            do {
                try book.append(row)
            } catch {
                throw abandon()
            }
            storedRows.append(itemID)
            // The phone shows its own file from its vault (a failure only
            // means it is not shown; it is still sent).
            try? configuration.files.vault.keep(file.bytes, scope: scope, id: row.localID)
            sending.append((itemID, file, sealed))
            localIDs.append(row.localID)
            return itemID
        }
        for (index, file) in files.enumerated() {
            _ = try store(file, localID: ids?.files[index] ?? UUID().uuidString, of: captionID)
        }
        if let captionID {
            let row = ChatRow(
                localID: ids?.caption ?? UUID().uuidString, scope: scope, direction: .outgoing, number: nil, itemID: captionID, role: "user",
                kind: .text, text: text, sentAt: self.clock.now().milliseconds, state: .draft, code: nil)
            do {
                try book.append(row)
            } catch {
                throw abandon()
            }
            storedRows.append(captionID)
            localIDs.append(row.localID)
        }
        for (index, file) in trailing.enumerated() {
            let itemID = try store(file, localID: ids?.trailing[index] ?? UUID().uuidString, of: nil)
            trailingItems.insert(itemID)
        }
        guard sends else {
            for itemID in storedRows { book.note(itemID, .refused, code: ChatRow.unsent) }
            return localIDs
        }
        let blossom = configuration.files.blossom
        let hosts = configuration.files.hosts
        let ledger = configuration.files.ledger
        let clock = self.clock
        let generation = fetchGeneration
        // (Round 1, R6) until the uploads are done, their records are not
        // the cleanup's: a PUT on its way may still commit.
        for item in sending { uploadingItems.insert(item.itemID) }
        Task { [weak self] in
            var ways: [FileUpload.Way] = []
            for item in sending {
                ways.append(await FileUpload.upload(
                    item.sealed, itemID: item.itemID, hosts: hosts, blossom: blossom, ledger: ledger, now: { clock.now().milliseconds }))
            }
            await self?.sent(sending, ways: ways, caption: captionID.map { ($0, text) }, trailing: trailingItems, scope: scope, generation: generation)
        }
        return localIDs
    }

    /// Right after the app was opened or the network changed, no relay is
    /// connected for a moment. That isn't "no connection" yet.
    private func waitForRelay() async {
        guard relaysUp == 0, !stopped else { return }
        if !connectionsResting { hub?.wake(now: clock.now()) }
        let end = ContinuousClock.now + .milliseconds(configuration.files.connectionWaitMilliseconds)
        while relaysUp == 0, !stopped, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// The uploads are done: each file is handed to the link with its
    /// description, then the caption.
    private func sent(
        _ sending: [(itemID: String, file: OutgoingFile, sealed: BlobCipher.Sealed)], ways uploaded: [FileUpload.Way],
        caption: (id: String, text: String)?, trailing: Set<String> = [], scope sentIn: ChatScope, generation: Int
    ) {
        defer { publish() }
        // (Round 1, R6) the uploads are over (each one answered or failed):
        // from here the cleanup's rule applies to their records.
        for item in sending { uploadingItems.remove(item.itemID) }
        // Another chat by now (a wipe, a removal) or another run: nothing is
        // handed to the link; the rows of that chat stay "not sent" when it
        // is read again (they never were in the link's file).
        guard !stopped, generation == fetchGeneration, scope == sentIn, book.scope == sentIn else { return }
        // (Round 2, RR1) the chat may have been deleted meanwhile, the
        // pairing standing: every row of the batch must still be there, or
        // nothing of it is handed over. (The uploads' records stay in the
        // ledger, which is not the chat: the cleanup deletes them.)
        let rowsThere = sending.allSatisfy { book.outgoing($0.itemID) != nil } && (caption.map { book.outgoing($0.id) != nil } ?? true)
        guard rowsThere else { return }
        // A text never goes without its files: when one of them can't go, all
        // of them and the text stay here. A voice note goes by itself.
        let held = caption != nil && zip(sending, uploaded).contains {
            !trailing.contains($0.itemID) && ($1 == .unreached || $1 == .refused)
        }
        let ways: [FileUpload.Way] = zip(sending, uploaded).map {
            held && !trailing.contains($0.itemID) && $1 != .refused ? .unreached : $1
        }
        let retryClock = clock
        // (Build 5) the files that join the caption, the caption, then the
        // trailing ones (a voice note recorded with them).
        func hand(_ item: (itemID: String, file: OutgoingFile, sealed: BlobCipher.Sealed), _ way: FileUpload.Way, joins: Bool) {
            let body: LinkEnvelope.Body
            switch way {
            case .hosts(let urls):
                body = .file(BlobCipher.description(
                    of: item.sealed, url: urls[0], fallbackURLs: Array(urls.dropFirst()), mimeType: item.file.mime, dimensions: item.file.dimensions))
            case .inline:
                body = .inlineFile(BlobCipher.description(
                    of: item.sealed, url: DirectMessage.inlineURL, mimeType: item.file.mime, dimensions: item.file.dimensions),
                    BlobCipher.base64(item.sealed.stored))
            case .refused:
                book.note(item.itemID, .refused, code: "too_large_for_relays")
                return
            case .unreached:
                book.note(item.itemID, .refused, code: ChatRow.notUploaded)
                return
            }
            custody.call = .other
            do {
                let effects = try machine.compose(
                    body, attachedTo: joins ? caption?.id : nil, now: clock.now(), entropy: &entropy, itemID: item.itemID,
                    fileName: item.file.name, fileClass: item.file.fileClass, retryClock: { retryClock.now() })
                book.note(item.itemID, .queued, code: nil)
                run(effects)
            } catch {
                book.note(item.itemID, .refused, code: ChatRow.unsent)
            }
        }
        for (item, way) in zip(sending, ways) where !trailing.contains(item.itemID) { hand(item, way, joins: true) }
        if let caption, held {
            book.note(caption.id, .refused, code: ChatRow.notUploaded)
        } else if let caption {
            custody.call = .other
            do {
                let effects = try machine.compose(
                    .chat(caption.text), now: clock.now(), entropy: &entropy, itemID: caption.id, retryClock: { retryClock.now() })
                book.note(caption.id, .queued, code: nil)
                run(effects)
            } catch {
                book.note(caption.id, .refused, code: ChatRow.unsent)
            }
        }
        for (item, way) in zip(sending, ways) where trailing.contains(item.itemID) { hand(item, way, joins: false) }
        upkeep()
    }

    /// Uploads whose file the computer has answered about (or that are
    /// older than the sweep) are deleted, with the key each was made with.
    private var deletingUploads: Set<String> = []
    /// (Round 3, R3-1) ledger writes a DELETE needed that failed: tried again
    /// at every pass, locally, without another DELETE. An owed update is the
    /// record's newest state (its attempts, its deadline, its final DELETE)
    /// and the selection reads it instead of the stored one when it is newer,
    /// so the deadline holds in this run whether or not the ledger took it.
    /// Memory only: after a restart an unsaved deadline is gone, so at most
    /// one DELETE goes before the next one waits again. An owed removal means
    /// the upload is settled. (Round 4) An owed write ends only when it is
    /// applied (R4-2: not because its record is out of view), and is applied
    /// only if nothing newer was saved since (R4-1: the ledger's
    /// `updateIfNewer`, `removeIfCurrent`).
    private var ledgerWritesOwed: [String: FileUpload.LedgerWrite] = [:]
    private func serviceUploads() {
        let ledger = configuration.files.ledger
        for (key, write) in ledgerWritesOwed where (try? write.apply(to: ledger)) != nil { ledgerWritesOwed[key] = nil }
        guard book.loaded, let records = try? ledger.records(), !records.isEmpty else { return }
        let now = clock.now().milliseconds
        let due: [UploadRecord] = records.compactMap { stored in
            let key = FileUpload.key(stored)
            guard !deletingUploads.contains(key) else { return nil }
            var record = stored
            switch ledgerWritesOwed[key] {
            case .remove?: return nil  // settled; only its removal is owed
            case .update(let newer)?: if newer.supersedes(stored) { record = newer }  // its deadline, not the stored one
            case nil: break
            }
            // (Round 1, R6) its PUT may still be on its way: a DELETE now
            // could be answered "not there" and the upload commit after it.
            guard !uploadingItems.contains(record.itemID) else { return nil }
            let aged = now - record.at >= FileUpload.sweepMilliseconds
            // (Round 3, R3-1) the sweep's final DELETE goes once, whatever
            // deadline an earlier attempt left.
            if aged, record.finalAttempted != true { return record }
            // (Round 2, RR3) a record kept after a "not there" or a failed
            // DELETE waits for its next DELETE (the backoff), also after the
            // sweep (round 3, R3-1).
            if let next = record.nextDeleteAt, now < next { return nil }
            if aged { return record }
            guard let row = book.outgoing(record.itemID) else {
                // An item of no row of this chat (another chat, erased):
                // nobody will acknowledge it.
                return book.scope != nil ? record : nil
            }
            return row.state != .draft && row.state != .queued ? record : nil
        }
        guard !due.isEmpty else { return }
        for record in due { deletingUploads.insert(FileUpload.key(record)) }
        let blossom = configuration.files.blossom
        let steps = configuration.files.deleteRetryMilliseconds
        Task { [weak self] in
            let outcomes = await FileUpload.delete(due, blossom: blossom, ledger: ledger, now: now, retrySteps: steps)
            await self?.uploadsDeleted(due, outcomes)
        }
    }

    private func uploadsDeleted(_ records: [UploadRecord], _ outcomes: [FileUpload.DeleteOutcome]) {
        for outcome in outcomes {
            ledgerWritesOwed[outcome.key] = outcome.saved ? nil : outcome.write
        }
        for record in records { deletingUploads.remove(FileUpload.key(record)) }
        if !stopped { publish() }
    }

    /// The user tapped a row to send it again.
    ///
    /// - "Not sent" (`refused` with `unsent`): it never was in the link's
    ///   file. It is handed over under its own item id.
    /// - "Not known" (`unknown`): it may have reached the assistant. The
    ///   user decides to send it again; it goes as a **new** item (another
    ///   id, written to the row before anything is handed over), never as
    ///   a resend the assistant could take for the old one. The row keeps
    ///   saying "not known" until the link's file holds the new item: a
    ///   write or a hand-over that fails, or an app that ends in between,
    ///   never turns "may have been delivered" into "not sent".
    ///
    /// Anything else is refused: a row on its way, a row the assistant has
    /// or refused.
    func retry(localID: String, scope expected: ChatScope? = nil) throws {
        guard !stopped else { throw Refusal.notReady }
        defer { publish() }
        guard !indeterminate else {
            upkeep()
            throw Refusal.unreadable
        }
        guard machine.currentPhase == .paired, hasKey, !machine.mustErase, book.loaded, !rowsUnsettled, let scope, scope == book.scope,
              expected == nil || expected == scope,
              let row = book.rows.first(where: { $0.localID == localID }), row.direction == .outgoing,
              // (Fifth slice) a file is sent again by choosing it again: its
              // sealed bytes and uploads are not kept for a retry.
              row.kind == .text else { throw Refusal.notReady }
        if row.state == .refused, row.code == ChatRow.unsent {
            book.note(row.itemID, .draft, code: nil)
            submit(itemID: row.itemID, text: row.text)
        } else if row.state == .unknown {
            let fresh = LinkHex.encode(entropy.nextBytes(8))
            do {
                try book.resubmit(localID: localID, itemID: fresh)
            } catch {
                // The write reported a failure and may have been written
                // (the store promises nothing then). Nothing is handed to
                // the link, and the chat is read again before anything
                // else: memory is the disk again, or there is no
                // connection until it can be read. Either way the row
                // still says "not known": the new id changes nothing else.
                book.distrust()
                upkeep()
                throw Refusal.storage
            }
            // Until the link's file holds the new item, what is known
            // about this text is what was known before: not known.
            submit(itemID: fresh, text: row.text, otherwise: (.unknown, nil))
        } else {
            throw Refusal.notReady
        }
        upkeep()
    }

    /// The user tapped a text of a pairing that ended, to send it now.
    ///
    /// Such a text is archive: it is never sent by itself, and it is not
    /// this pairing's (its number, its item, its answers were another
    /// link's). The user's tap makes a **new** text of the chat of this
    /// moment, with the same words, under a new id and a new item; the old
    /// row says "sent again later" from the same durable step
    /// (`ChatStore.carry`), so it cannot be tapped twice, and it keeps
    /// saying what was typed then. Only a text that was not answered may
    /// be sent again: one that never left, or one of which it is not
    /// known what became of it (it may have reached the computer: the
    /// user decides).
    func carry(localID: String, scope expected: ChatScope? = nil) throws {
        guard !stopped else { throw Refusal.notReady }
        defer { publish() }
        guard !indeterminate else {
            upkeep()
            throw Refusal.unreadable
        }
        guard machine.currentPhase == .paired, hasKey, !machine.mustErase, book.loaded, !rowsUnsettled, let scope, scope == book.scope,
              expected == nil || expected == scope else { throw Refusal.notReady }
        guard case .value(let stored) = chat.rows(of: scope.assistant),
              let old = stored.first(where: { $0.localID == localID }), old.scope != scope, old.kind == .text, PhoneHost.maySendAgain(old) else {
            throw Refusal.notReady
        }
        let row = ChatRow(
            localID: UUID().uuidString, scope: scope, direction: .outgoing, number: nil, itemID: LinkHex.encode(entropy.nextBytes(8)),
            role: "user", kind: .text, text: old.text, sentAt: clock.now().milliseconds, state: .draft, code: nil)
        do {
            try chat.carry(localID: localID, as: row)
        } catch {
            // The write reported a failure and may have been written:
            // nothing is handed to the link, and both the chat and what
            // is kept are read again. If the new row is there it is a
            // draft the link never had (shown as not sent, a tap sends
            // it), and the old one says it was sent again: once, not twice.
            book.distrust()
            shelfStale = true
            upkeep()
            throw Refusal.storage
        }
        book.adopt(row)
        shelfStale = true
        submit(itemID: row.itemID, text: row.text)
        upkeep()
    }

    /// Whether a row of a pairing that ended may be sent again by the
    /// user: a text typed on this phone that the assistant did not answer.
    static func maySendAgain(_ row: ChatRow) -> Bool {
        guard row.direction == .outgoing, row.kind == .text else { return false }
        switch row.state {
        case .draft, .queued, .unknown: return true
        case .refused: return row.code == ChatRow.unsent
        case .accepted, .settled, .resent, .shown: return false
        }
    }

    /// "Delete this chat": the user's own, with or without a pairing. It
    /// is owed durably from this call on (a crash in the middle does not
    /// leave the chat behind), and done at once when it can be: every row
    /// of that assistant, whatever pairing it is of, the assistant's entry
    /// among the kept chats, and what an interrupted write left beside the
    /// link's file. A pairing with that assistant stands: its chat is
    /// empty from here on. (A text that is still on its way to the
    /// computer stays in the link's file until it is answered: it was
    /// sent, and deleting the chat does not take it back.)
    ///
    /// **The write of the duty may report a failure and have been written
    /// all the same** (the store promises nothing then). So the duty is
    /// read back:
    /// - it is there: the deletion goes on as if the write had said so;
    /// - it is not there: nothing was recorded, nothing is deleted, and
    ///   the caller is told (`Refusal.storage`);
    /// - the list cannot be read: not known. The chat is held back all the
    ///   same (were the duty on the disk, the next run would erase what
    ///   this run went on storing and acknowledging), the request is kept
    ///   and written again when the list can be read, and the caller is
    ///   told that it is not known (`Refusal.unreadable`).
    func deleteChat(assistant: String) throws {
        guard !stopped else { throw Refusal.notReady }
        if assistant == scope?.assistant { forgetBinding = UUID() }
        defer { publish() }
        var settled = true
        do {
            try chat.owe(assistant: assistant)
        } catch {
            switch readOwed() {
            case .value(let owed) where owed.contains(where: { LinkText.same($0, assistant) }):
                // It is there: recorded.
                break
            case .unreadable:
                settled = false
            default:
                // The list was read and the request is not in it.
                throw Refusal.storage
            }
        }
        if !settled, !wanted.contains(where: { LinkText.same($0, assistant) }) { wanted.append(assistant) }
        deletionsOwed = settled ? true : nil
        deleteNotBefore = nil
        // Owed from here on: it is not shown again, done or not, and
        // nothing more is written into it.
        hold(assistant)
        upkeep()
        if !settled { throw Refusal.unreadable }
    }

    /// The chat of `assistant` is to be deleted and is not erased yet. If
    /// it is the chat of this moment, it is empty and not read from here
    /// on (`loadChat`): what would be stored in it meanwhile (a text, an
    /// entry of the assistant, which would then be acknowledged) would be
    /// erased with it by the try that succeeds. What the host holds of
    /// that assistant beside the live chat goes at this very moment too
    /// (`unshelve`), whatever can be read afterwards.
    private func hold(_ assistant: String) {
        if !owedDeletions.contains(where: { LinkText.same($0, assistant) }) { owedDeletions.append(assistant) }
        // (Round 2, RR1) what is being received for that chat ends here, also
        // while the pairing stands: a fetch that answers afterwards finds no
        // record (and no row) and keeps nothing.
        for (key, file) in receiving where LinkText.same(key.scope.assistant, assistant) {
            receiving[key] = nil
            filesUnsaved.remove(file.localID)
        }
        if book.scope.map({ LinkText.same($0.assistant, assistant) }) == true, book.loaded || !book.rows.isEmpty {
            book.emptied()
            forgetEvidence()
        }
        unshelve(assistant)
    }

    /// The chat of `assistant` is deleted or erased, or is to be: what
    /// the host holds of it in memory beside the live chat (the rows of
    /// its ended pairings, its entry among the kept chats) goes **now**,
    /// and the interface is told now. It does not wait for the store to
    /// be read again: a store that cannot be read at that moment would
    /// leave a chat on the screen that is erased, or about to be.
    private func unshelve(_ assistant: String) {
        // (A shelf of that assistant with no row in it holds nothing to
        // drop: it stays until what is kept is read again.)
        if let held = shelf, LinkText.same(held.assistant, assistant), !held.rows.isEmpty {
            shelf = nil
            shelfChanged = true
        }
        if known.contains(where: { LinkText.same($0.assistant, assistant) }) {
            known.removeAll { LinkText.same($0.assistant, assistant) }
            shelfChanged = true
        }
        shelfStale = true
    }

    /// The same for what the phone kept of an assistant from before a
    /// wipe: those rows go from what is shown, now.
    private func unshelve(_ purge: Purge) {
        guard var held = shelf, LinkText.same(held.assistant, purge.assistant),
              held.rows.contains(where: { $0.scope.wipe < purge.before }) else { return }
        held.rows.removeAll { $0.scope.wipe < purge.before }
        shelf = held
        shelfChanged = true
    }

    /// The pairing of this moment is of a later wipe generation than rows
    /// held of its assistant beside the live chat: those rows are from
    /// before a wipe this phone did not see, and they go from what is
    /// shown **now**, before anything is reported. The pairing's own
    /// generation says so: no read of the store is needed, and none is
    /// waited for. (They went only after a read of the purge duties or of
    /// the kept rows; with the store unreadable when the newer generation
    /// was learned, the old archive stayed on the screen: Codex, round 3,
    /// RR2.) Asked at every report (`publish`), so no report pairs a
    /// newer generation with rows from before it.
    private func withdrawPreWipe() {
        guard !indeterminate, machine.currentPhase == .paired, let scope, scope.wipe > 0 else { return }
        unshelve(Purge(assistant: scope.assistant, before: scope.wipe))
    }

    /// The user looks at the chat of another assistant the phone keeps one
    /// of (nil: the one of the pairing, or the most recent one).
    func view(assistant: String?) {
        guard !stopped else { return }
        viewing = assistant
        shelfStale = true
        upkeep()
        publish()
    }

    static let unsent = ChatRow.unsent

    /// Hands a row's text to the link, under the row's item id.
    ///
    /// `otherwise`: what the row says when the link's file turns out not
    /// to hold the item. For a first submission that is "not sent" (it
    /// never left the phone). For a row of unknown outcome that is sent
    /// again it is still "not known": this submission did not leave, and
    /// the one before it may have.
    private func submit(itemID: String, text: String, otherwise: (state: ChatRow.State, code: String?) = (.refused, ChatRow.unsent)) {
        guard let bytes = LinkHex.decode(itemID) else { return }
        var leading = LeadingEntropy(leading: bytes)
        let retryClock = clock
        custody.call = .other
        do {
            let effects = try machine.compose(.chat(text), now: clock.now(), entropy: &leading, retryClock: { retryClock.now() })
            let made = effects.compactMap { effect -> String? in
                if case .transmit(let transmission) = effect { return transmission.rumor.tagValues("mid").first }
                return nil
            }.first
            if made != itemID { report(.problem("the link gave an item another id than the chat's row")) }
            book.note(itemID, .queued, code: nil)
            run(effects)
        } catch {
            // The link's save reported a failure. What the file holds says
            // what became of the text: by the item's own id, read now.
            if indeterminate {
                // The file cannot be read back: the row stays a draft, and
                // is settled from the file when it can be read.
                rowsUnsettled = true
            } else if let waiting = LinkFileProbe.waitingItemIDs(in: files) {
                book.note(itemID, waiting.contains(itemID) ? .queued : otherwise.state, code: waiting.contains(itemID) ? nil : otherwise.code)
            } else {
                rowsUnsettled = true
            }
        }
    }

    /// This run's own proof of the live, authenticated chat, for a first
    /// key. Kept across a loss of connectivity. A new host must corroborate
    /// the device again: the link document has no device key.
    private var confirmedBinding: UUID? {
        guard !stopped, !indeterminate, hasKey, let scope = deskScope,
              machine.device == key.publicKey, paired == machine.assistant,
              configuration.slot.assistant == nil || configuration.slot.assistant == machine.assistant,
              let epoch = machine.pairingGeneration,
              confirmedChat == AssistantJournal.Owner(scope: scope, pairing: epoch),
              givingUp == nil, removedRequest == nil, unresolvedFarewell != scope.device,
              !machine.mustErase, !sweepOwed, !shelfStale, book.loaded, book.scope == scope, !rowsUnsettled,
              wanted.isEmpty, deletionsOwed == false, purgesOwed == false,
              scope.wipe == 0 || purgeNoted == scope, desk.scope == scope,
              desk.operations.report.pending == nil,
              !desk.operations.report.revoked else { return nil }
        for record in desk.records {
            guard case .command(.unpair) = record.ask else { continue }
            switch record.phase {
            case .notSent, .refused, .done: break
            case .waiting, .unsure, .notKnown, .noAnswer: return nil
            }
        }
        return forgetBinding
    }

    /// Validate with PhoneLink's full decoder, without running effects.
    /// Unlike ordinary startup, absence cannot prove an unpaired state.
    private struct SavedDocument: LinkStorage {
        let files: any PhoneLinkFiles

        func load(_ file: LinkFile) -> LinkStored {
            guard case .bytes(let bytes) = files.load(file) else { return .unreadable }
            return .bytes(bytes)
        }

        func save(_ file: LinkFile, _ bytes: [UInt8]) throws { throw Refusal.notReady }
    }

    private func savedDocument() -> PhoneLink {
        var saved = PhoneLink(device: machine.device, storage: SavedDocument(files: files))
        saved.start()
        return saved
    }

    /// "Forget this assistant": tells it, ends the pairing. What becomes
    /// of the chat is `Retention.forgetErasesChat`'s to say, here and
    /// nowhere else: it stays on the phone (the pairing's rows are settled
    /// and the assistant remembered before the link's file lets the
    /// pairing go, `LinkCustody`), or the link owes its erase from the
    /// same save. A pairing that is still being made is given up the same
    /// way (it has no chat).
    ///
    /// `expected`, `scope`: the assistant and the chat the user meant.
    /// Another pairing than that one is left alone.
    ///
    /// `device`: the pairing the user meant, by its device key (what a
    /// question on the screen was opened about).
    ///
    /// Only a pairing's forget can erase (`Configuration.forgetErasesChat`,
    /// or `erase`: "Remove this computer" with its chats, where the erase is
    /// owed from the same save that ends the pairing).
    @discardableResult
    func forget(expected: String? = nil, scope asked: ChatScope? = nil, device: String? = nil,
                erase asksErase: Bool = false) -> Forgetting {
        guard !stopped else { return .unchanged }
        defer { publish() }
        guard !indeterminate else {
            upkeep()
            return .unreadable
        }
        if let expected, machine.assistant?.hex != expected { return .unchanged }
        if let asked, asked != scope { return .unchanged }
        if let device, !(hasKey && LinkText.same(key.publicKey.hex, device)) { return .unchanged }
        custody.call = .other
        // What becomes of the chat is the retention rule's to say for a
        // pairing. A request to be paired that is given up (the user
        // closed the screen that says "connecting…"), and one that was
        // left over by an earlier run, is not a pairing: giving it up
        // never erases the chat the phone keeps of an earlier pairing
        // with that assistant, whatever the rule says. (The link would
        // record that erase if it were asked to.)
        let erase = (configuration.forgetErasesChat || asksErase) && machine.currentPhase == .paired
        let effects = machine.forget(erase: erase, now: clock.now())
        // What it came to is read from the link's state after the call,
        // not from its phase alone: a request that was left over is
        // `unpaired` before and after, whether or not its end was saved.
        let unknown = indeterminate
        let over = !unknown && machine.currentPhase == .unpaired && machine.assistant == nil
        run(effects)
        upkeep()
        if unknown { return .undetermined }
        return over ? .ended : .unchanged
    }

    /// Whether the chat kept of `assistant` is still as the pairing `device`
    /// left it: no later pairing has written in it. Nil: not known now.
    func keepsChat(of assistant: String, from device: String) -> Bool? {
        guard !stopped, !indeterminate else { return nil }
        switch chat.known() {
        case .unreadable: return nil
        case .absent: return false
        case .value(let kept):
            guard kept.contains(where: { LinkText.same($0.assistant, assistant) }) else { return false }
        }
        switch chat.rows(of: assistant) {
        case .unreadable: return nil
        case .absent: return true
        case .value(let rows): return rows.last.map { LinkText.same($0.scope.device, device) } ?? true
        }
    }

    /// The user has seen that the computer removed this phone while it
    /// was asking to be paired.
    func acknowledgeRemoval() {
        guard !stopped, removedRequest != nil else { return }
        removedRequest = nil
        publish()
    }

    /// The app is active again: whatever waited for its time is tried now,
    /// and a relay that waits is dialled. A new session is opened only when
    /// the app was behind or none is open. A question of the system, such as
    /// Face ID, or a look at Control Center leaves the session as it is, and
    /// with it whatever is being confirmed on it.
    func foreground() {
        guard !stopped else { return }
        let away = behindSinceDeparture || !machine.isReconciled
        // (Build 5) the connections are dialled again at once, and the ones
        // that look up are checked within seconds (`RelayHub.wake`).
        connectionsResting = false
        behindSinceDeparture = false
        hub?.wake(now: clock.now())
        presenceWanted = "active"
        if away { desk.waitAgain(now: clock.now().milliseconds) }
        lastSessionAt = nil
        eraseNotBefore = nil
        leftoverNotBefore = nil
        giveUpNotBefore = nil
        readFailures = 0
        recover(force: true)
        serviceGiveUp()
        upkeep()
        if away, machine.currentPhase == .paired, relaysUp > 0, book.loaded, !rowsUnsettled, !indeterminate { begin() }
        upkeep()
        publish()
    }

    /// (Engine-sync slice, the CLI's S11) the app is in front, as it is when
    /// it starts in front (the interface's first change of phase may never
    /// come): said to the computer in the next session, nothing else.
    func inFront() {
        guard !stopped else { return }
        presenceWanted = "active"
        upkeep()
        publish()
    }

    /// (Engine-sync slice, the CLI's S11) the app went behind: the computer
    /// is told at once if a session is open (it then counts this phone as
    /// absent and wakes it for what it writes), else at the next session.
    func background() {
        guard !stopped else { return }
        presenceWanted = "background"
        // (Codex round 3) a second departure without a return between is the
        // same departure (as the app counts it).
        if !behindSinceDeparture { departures += 1 }
        behindSinceDeparture = true
        upkeep()
        publish()
    }

    /// (Build 5) the app's extra time behind is over (`LiveLink`'s background
    /// task): the relay connections are closed cleanly, and none is dialled
    /// (by this hub or by one made meanwhile) until `foreground`. Nothing of
    /// the link is touched: what waits is sent when the app is back.
    ///
    /// (Codex rounds 1 and 2, finding 6) `departure`: which departure it is
    /// for (the app's count of `background` calls, the same as this host's:
    /// each reaches it once, in order). It may arrive late or early: it does
    /// nothing unless that departure has reached the host and the app has not
    /// come back to the front since (`foreground`). True: the connections were
    /// closed by this call, or were already closed for that departure.
    @discardableResult
    func restConnections(departure: Int) -> Bool {
        guard !stopped, behindSinceDeparture, departure == departures else { return false }
        connectionsResting = true
        if let hub { handle(hub.rest(now: clock.now()), from: hub) }
        publish()
        return true
    }

    /// (Build 5) how many times the app went behind (`background`).
    private(set) var departures = 0

    /// (Build 5) see `restConnections`.
    private var connectionsResting = false
    /// (Build 5) the app went behind and has not come back since.
    private var behindSinceDeparture = false


    /// (Engine-sync slice) the push address of this moment (push slice: the
    /// live link's `pushSink`, from `PushEnrollment`; tests): registered once
    /// with the pairing, again when it changes.
    func setPushToken(_ token: PushToken?) {
        guard !stopped else { return }
        pushToken = token
        upkeep()
        publish()
    }

    func snapshot() -> Snapshot {
        Snapshot(
            phase: machine.currentPhase, reconciled: machine.isReconciled, opening: machine.isOpeningSession,
            mustErase: machine.mustErase, relaysUp: relaysUp, relays: hub?.status ?? [], assistant: machine.assistant?.hex,
            assistantName: machine.assistantName, device: hasKey ? key.publicKey.hex : nil, indeterminate: indeterminate,
            unreadable: indeterminate && readFailures > 2,
            scope: scope, known: indeterminate ? [] : known,
            connectedAssistants: connectedSinceScan,
            pairingExpires: !indeterminate && machine.currentPhase == .pairing ? pairingExpires : nil,
            removedWhilePairing: removedRequest, unsettledDeletions: wanted,
            unanswered: machine.unanswered, storedThrough: machine.storedThrough, sessions: sessions,
            waitingPublishes: hub?.waiting ?? 0, counted: counted, chatLoaded: book.loaded, readingPauses: reading.pauses,
            mostFramesWaiting: reading.most, custodyRefusals: custody.refusals, withdrawn: withdrawn + (hub?.counters.ticketsWithdrawn ?? 0),
            peakInFlight: max(peakInFlight, hub?.counters.peakInFlight ?? 0),
            remote: indeterminate ? RemoteDesk.Report() : desk.report,
            filesReceiving: indeterminate ? [] : receiving.filter { $0.key.scope == scope }.map(\.value.localID).sorted(),
            filesSettled: filesSettled,
            filesUnsaved: indeterminate ? [] : receiving.filter { $0.key.scope == scope && filesUnsaved.contains($0.value.localID) }
                .map(\.value.localID).sorted(),
            uploadsDeleting: deletingUploads.count, uploadRecordsUnsaved: ledgerWritesOwed.count,
            relaysAdopted: relaysAdopted, presenceSaid: machine.isReconciled ? hub?.presenceSaid : nil,
            push: push.word)
    }

    func currentRows() -> [ChatRow] { book.rows }

    /// Item ids of rows for which a relay accepted a wrap of every part.
    private var relayed: Set<String> {
        Set(parts.compactMap { itemID, numbers in
            !numbers.isEmpty && numbers.isSubset(of: relayOK[itemID] ?? []) ? itemID : nil
        })
    }

    /// Tells the interface what changed.
    private func publish() {
        withdrawPreWipe()
        let now = snapshot()
        var chat: ChatReport?
        if book.changed || shelfChanged {
            book.changed = false
            shelfChanged = false
            chat = ChatReport(scope: book.scope, rows: book.rows, relayed: relayed, shelf: shelf)
        }
        guard chat != nil || now != lastSnapshot else { return }
        lastSnapshot = now
        report(.state(now, chat: chat))
    }

    // MARK: Relays

    /// The set in canonical form; an address that is not one stands for
    /// itself (it can never equal a dialled one).
    private static func canonical(_ addresses: [String]) -> Set<String> {
        Set(addresses.map { RelayAddress($0)?.canonical ?? "invalid:" + $0 })
    }

    private func admitted(_ addresses: [String]) -> [RelayAddress]? {
        var out: [RelayAddress] = []
        for text in addresses {
            guard let address = RelayAddress(text), RelayDialRule.admits(address) else { return nil }
            out.append(address)
        }
        return out.isEmpty ? nil : out
    }

    private func plug(_ addresses: [String]) -> Bool {
        guard let admitted = admitted(addresses) else { return false }
        connect(admitted)
        return true
    }

    private func connect(_ addresses: [RelayAddress]) {
        // One hub at a time, and one way for a hub to end.
        retire()
        hubNumber += 1
        let number = hubNumber
        let sink = inboundSink
        let reading = self.reading
        let hub = RelayHub(addresses: addresses, identity: key, factory: factory, timing: configuration.timing) { line, serial, event in
            // A frame is counted before it is queued; what the gate says
            // goes back to the socket: read on, or not until told.
            var more = true
            if case .text = event { more = reading.arrived() }
            sink.yield(Inbound(hub: number, line: line, serial: serial, event: .socket(event)))
            return more
        }
        self.hub = hub
        hubRelays = Set(addresses.map(\.canonical))
        relaysUp = 0
        closeAt = nil
        if connectionsResting { _ = hub.rest(now: clock.now()) }
        hub.start(now: clock.now())
    }

    /// Ends the relay hub, **and with it the link's session**. The hub is
    /// ended when this returns: what its sockets still report carries its
    /// number and is dropped.
    ///
    /// This is the only place a hub ends, whoever asked (the storage or
    /// the chat stopped being readable, the pairing ended, a new pairing
    /// begins, the host starts or stops). A hub the host ends itself
    /// reports nothing, so the link would never hear that every connection
    /// is gone: it is told here. Without that the link kept a reconciled
    /// session across a time with no connection at all; the next hub
    /// opened no new one, and what a relay had kept (an entry from before
    /// a wipe on the computer) was shown and acknowledged before the
    /// computer's hello could say otherwise.
    private func retire() {
        closeOperations()
        guard let hub else { return }
        withdrawn += hub.counters.ticketsWithdrawn
        peakInFlight = max(peakInFlight, hub.counters.peakInFlight)
        self.hub = nil
        hubRelays = nil
        relaysUp = 0
        closeAt = nil
        hub.shut()
        machine.linkDown()
    }

    /// Something from the queue the relays fill: an event of a socket, in
    /// the order the socket gave it, or the hub's turn.
    private func take(_ item: Inbound) {
        // What was counted when it was queued is counted out again here,
        // whatever becomes of it; and the sockets read on when there is room.
        var room = false
        switch item.event {
        case .socket(.text): room = reading.taken()
        case .turn: turnPosted = false
        default: break
        }
        guard !stopped else { return }
        if room { hub?.resumeReading() }
        guard let hub, item.hub == hubNumber else {
            pace()
            return
        }
        switch item.event {
        case .socket(let event):
            handle(hub.socketEvent(line: item.line, serial: item.serial, event, now: clock.now()), from: hub)
        case .turn:
            hub.turn(now: clock.now())
        }
        upkeep()
        publish()
    }

    /// The hub can make a wrap: it gets its turn behind whatever is in the
    /// queue already, one turn at a time.
    private func pace() {
        guard let hub, hub.wantsTurn, !turnPosted, !stopped else { return }
        turnPosted = true
        inboundSink.yield(Inbound(hub: hubNumber, line: 0, serial: 0, event: .turn))
    }

    private func handle(_ events: [RelayHub.Event], from source: RelayHub) {
        for event in events {
            // The hub was ended while its events were worked on (the
            // link's file stopped being readable): the rest is not ours.
            guard let hub, hub === source else { return }
            switch event {
            case .connectivity(let up):
                let before = relaysUp
                relaysUp = up
                desk.waitAgain(now: clock.now().milliseconds)
                // Every connection is gone: what arrives after the next
                // one waits for a new session.
                if up == 0, before > 0 {
                    machine.linkDown()
                    closeOperations()
                }
            case .published(let transmission):
                if let question = transmission.unnumberedControl?.requestID {
                    desk.relayTook(question: question, now: clock.now().milliseconds)
                    continue
                }
                // A relay has a wrap of this part: evidence for "sent".
                guard let itemID = transmission.rumor.tagValues("mid").first, let number = transmission.rumor.tagValues("seq").first,
                      parts[itemID] != nil else { continue }
                if relayOK[itemID, default: []].insert(number).inserted, book.outgoing(itemID) != nil { book.changed = true }
            case .wrap(let wrap):
                let now = clock.now()
                let gate = machine
                switch intake.take(wrap, recipient: key, now: now, admits: { gate.admitsSigner($0) }) {
                case .opened(let opened):
                    // What the link's state alone does not say afterwards:
                    // whether this was the computer's removal, and what it
                    // ended (a request that was still being made, or one
                    // an earlier run left over).
                    let farewell = PhoneHost.isFarewell(opened)
                    let asking = machine.currentPhase == .pairing
                    let stray = leftover != nil
                    let name = machine.assistantName
                    // Whom a farewell would end: the assistant the link's
                    // file names (a pairing, a request, a leftover).
                    let named = machine.assistant
                    // What the storage cannot see by itself: whose answer
                    // this is, and which numbers a hello calls lost.
                    custody.call = PhoneHost.call(for: opened)
                    let effects = machine.receive(opened, now: now, entropy: &entropy)
                    // Even a failed save must not let a local keep outrun
                    // an authenticated removal that the relay will retry.
                    if farewell { unresolvedFarewell = gate.device.hex }
                    // A hello can announce a wipe whose save fails. Until
                    // another authenticated reconciliation, the old chat
                    // can no longer authorize a local removal.
                    if case .control(let hello) = opened.envelope.body, hello.type == .hello,
                       let wipe = hello.number("wipe"), wipe > gate.wipeGeneration {
                        confirmedChat = nil
                    }
                    // Only the hello accepted by PhoneLink for this fresh
                    // challenge can corroborate the pair_ok epoch.
                    if !gate.isReconciled, machine.isReconciled {
                        sessionPairing = nil
                        if case .control(let hello) = opened.envelope.body, hello.type == .hello {
                            sessionPairing = hello.number("pairing")
                            // PhoneLink can open a session itself, without
                            // incrementing the host's begin() counter.
                            if let challenge = hello.text("n") {
                                hub.beginPresenceSession(recipient: opened.signer, challenge: challenge, wipe: machine.wipeGeneration)
                            }
                        }
                        confirmedChat = nil
                        if let epoch = machine.pairingGeneration, epoch == sessionPairing, let scope {
                            confirmedChat = AssistantJournal.Owner(scope: scope, pairing: epoch)
                            forgetBinding = UUID()
                        }
                    }
                    // The numbered result can be acknowledged first. When
                    // its outgoing request leaves later (by receipt or by
                    // the session counter), finish the same reconciliation.
                    if machine.unanswered < gate.unanswered, let scope = deskScope, scope.wipe == gate.wipeGeneration {
                        switch custody.call {
                        case .hello:
                            reconcileUpdates(scope)
                        case .answer(let id, _, _, _) where (try? chat.updateRequests.isUpdate(id, scope: scope)) == true:
                            reconcileUpdates(scope)
                        default: break
                        }
                    }
                    custody.call = .other
                    desk.heard(now: now.milliseconds)
                    // The computer removed a phone that was still asking:
                    // the request is over, and the screen that says
                    // "connecting…" is told why. By the link's state, not
                    // by its effects: a save that took effect and reported
                    // a failure hands back none.
                    if farewell, asking, !indeterminate, machine.currentPhase == .unpaired, machine.assistant == nil {
                        removedRequest = name
                    }
                    run(effects)
                    // **A farewell the link did not take** (its file could
                    // not be written and still names that assistant: a
                    // farewell that is taken always clears the name). The
                    // wrap at the relay may be the only copy there will
                    // ever be: a phone that is still asking is told again
                    // only while it goes on asking in this run (after a
                    // restart its request is left over, and a leftover
                    // says nothing), and a leftover is never told again.
                    // So, in every phase, the wrap is **kept**: the relays
                    // are not asked to forget it, and it is not remembered
                    // as seen (a new intake: the same wrap is taken when
                    // it comes again, from another relay, at the next
                    // connection, or after a restart).
                    var untaken = false
                    if farewell, !indeterminate, let named, let still = machine.assistant { untaken = LinkText.same(still.hex, named.hex) }
                    if untaken { intake = LinkIntake() }
                    if untaken, stray, leftover != nil {
                        // A leftover transmits nothing, so nothing makes a
                        // relay hand the wrap over again on this
                        // connection: the hub ends, and the relays are
                        // asked again after a wait (`attend`).
                        retire()
                        leftoverFailures += 1
                        leftoverNotBefore = LinkTime(milliseconds: now.milliseconds + wait(afterFailures: leftoverFailures))
                        return
                    }
                    // Dealt with (and stored, where there was something to
                    // store): the relays are asked to forget it. Not when
                    // the link stopped knowing its file while it worked on
                    // the wrap: `upkeep` ends the hub, this request with it.
                    if opened.stored, !indeterminate, !untaken { self.hub?.requestDeletion(of: [opened.wrapID], now: now) }
                case .refused(.duplicate):
                    if wrap.kind == GiftWrap.durableKind { hub.requestDeletion(of: [wrap.id], now: now) }
                case .refused:
                    break
                }
            }
        }
    }

    /// Whether what was opened is the computer's farewell, in the form
    /// the link takes one in (`unpaired` outside the numbered stream, in
    /// a stored wrap: the link's own rule). The link decides whether it
    /// takes it; the host only needs to know what it handed over. An
    /// `unpaired` in any other form is not one: the link refuses it for
    /// its shape, and it is a wrap that was dealt with like any other.
    private static func isFarewell(_ opened: LinkIntake.Opened) -> Bool {
        guard case .control(let message) = opened.envelope.body, opened.envelope.number == nil, message.type == .unpaired else {
            return false
        }
        return message.transport(sentBy: .assistant) == .durable && opened.stored
    }

    /// What a wrap of the assistant is about, as far as the chat's custody
    /// needs it. It decides nothing: the link decides what it takes, and
    /// the custody acts only on what the link's save then lets go.
    private static func call(for opened: LinkIntake.Opened) -> LinkCall {
        guard case .control(let message) = opened.envelope.body, opened.envelope.number == nil else { return .other }
        let fields = message.json
        switch message.type {
        case .ack:
            guard let itemID = fields.member("mid")?.stringValue, let number = fields.member("seq")?.integerValue,
                  let word = fields.member("state")?.stringValue else { return .other }
            return LinkCall.answer(itemID: itemID, number: number, word: word, code: fields.member("code")?.stringValue)
        case .hello:
            guard let floor = fields.member("floor")?.integerValue, let cutoff = fields.member("cutoff")?.integerValue else {
                return .hello(lostThrough: nil)
            }
            return .hello(lostThrough: floor > cutoff ? floor : nil)
        default:
            return .other
        }
    }

    /// Time passes. The app's ticker calls this; the tests call it themselves.
    func tick() {
        guard !stopped else { return }
        recover()
        if sweepOwed, !indeterminate { sweep() }
        // (Before the link's own tick, which would ask again.)
        serviceGiveUp()
        let now = clock.now()
        if let hub { handle(hub.tick(now: now, readingPaused: reading.isPaused), from: hub) }
        custody.call = .other
        run(machine.tick(now: now, entropy: &entropy))
        upkeep()
        serviceAcknowledgement()
        serviceFiles()
        serviceUploads()
        if let closeAt, let hub, machine.currentPhase != .paired, machine.currentPhase != .pairing,
           hub.waiting == 0 || clock.now() >= closeAt {
            retire()
        }
        publish()
    }

    /// After every operation: what the link's state asks of the host,
    /// whether or not an effect said so.
    private func upkeep() {
        // A write of the link's file that failed may have left its copy
        // beside the file (its own removal is not checked), or replaced
        // the file without the directory's flush: both are the sweep's
        // work, in this run and not only at the next start.
        if custody.takeFailedWrite() { sweepOwed = true }
        if custody.takeEndedPairing() {
            shelfStale = true
            // The step that ended the pairing recorded, in the chat's
            // store, the duty to erase what is from before a wipe, if
            // there was any (`ChatStore.endPairing`): what the host read
            // of those duties before is not what is stored any more.
            purgesOwed = nil
        }
        if custody.takeRefusedEnding() {
            // (That write reported a failure and may have been written all
            // the same, the purge duty with it: read again.)
            purgesOwed = nil
            // A removal on the computer, or "forget", could not be written
            // to the chat: the pairing stands. (The computer tells a
            // removed phone again when it hears it; the user is told that
            // "forget" did nothing, `ChatFront`.)
            report(.problem("the end of the pairing could not be written to the chat: the pairing stands"))
        }
        suspend()
        reconcile()
        withhold()
        loadChat()
        settleRows()
        serviceErasures()
        serviceDeletions()
        if !indeterminate, machine.currentPhase == .unpaired, hasKey, clearedUpdateDevice != key.publicKey.hex {
            // Custody prepares the archive before the link saves. Only
            // this confirmed state permits dropping its reply markers.
            do {
                try chat.updateRequests.removeUpdatesAfterUnpairing(device: key.publicKey.hex)
                clearedUpdateDevice = key.publicKey.hex
            } catch {
                // Retry on the next upkeep.
            }
        }
        readConnected()
        notePurge()
        servicePurges()
        loadChat()
        settleRows()
        refreshShelf()
        transport()
        drive()
        serviceDesk()
        servicePresence()
        servicePush()
        // A save, even during the last service above, can restart the link.
        if !machine.isReconciled { hub?.endPresenceSession() }
        pace()
        suspend()
    }

    private var connectedSinceScan: Set<String>? {
        !indeterminate && hasKey && connectedAssistants?.device == key.publicKey ? connectedAssistants?.ids : nil
    }

    private func readConnected() {
        guard !indeterminate, machine.currentPhase == .paired, hasKey, connectedAssistants?.device != key.publicKey,
              let store = chat.assistantOperations, let ids = try? store.boundAssistants(device: key.publicKey) else { return }
        connectedAssistants = (key.publicKey, ids)
    }

    /// Another assistant of this computer is connected. Kept with this
    /// pairing: when it is not connected any more, somebody ended that, and
    /// it stays away until the computer is scanned again. Asked again by
    /// the caller while it is not in the snapshot.
    func noteConnected(_ assistant: AssistantIdentity, computer: LinkPublicKey, device: String) {
        guard !stopped, machine.currentPhase == .paired, hasKey, key.publicKey.hex == device,
              let id = assistant.key?.hex, connectedSinceScan?.contains(id) == false, let store = chat.assistantOperations,
              (try? store.bindAssistant(assistant, computer: computer, device: key.publicKey)) != nil else { return }
        connectedAssistants?.ids.insert(id)
        publish()
    }

    /// The key or the link's file cannot be read: whether there is a
    /// pairing is not known, and what the link holds in memory is the
    /// document from before the last save.
    private var indeterminate: Bool {
        !keyRead || machine.currentPhase == .paused || machine.currentPhase == .idle
    }

    /// No pairing known, no transport. Wraps seen so far are forgotten too:
    /// one that was being worked on when the file stopped being readable
    /// was not dealt with, and must not be taken for a duplicate later.
    private func suspend() {
        guard indeterminate else { return }
        intake = LinkIntake()
        retire()
    }

    /// The pairing, as the link's state has it now, against what the host
    /// believed. The end of a pairing is seen here, with or without an
    /// effect: what still waited to be published to that assistant is
    /// withdrawn; the connections close when nothing waits.
    private func reconcile() {
        let phase = machine.currentPhase
        guard !indeterminate else { return }
        let current = phase == .paired || phase == .pairing ? machine.assistant : nil
        if let former = paired, current.map({ LinkText.same($0.hex, former.hex) }) != true {
            hub?.cancel(recipient: former)
            paired = nil
            // The chat of a pairing that ended stays on the phone (it was
            // settled before the link's file let the pairing go,
            // `LinkCustody`); only an erase the link owes takes it, and
            // that is `serviceErasures`' work. What an interrupted write
            // left beside the link's file is of that pairing: it goes.
            shelfStale = true
            pairingExpires = nil
            sweep()
            // The farewell, if there is one, gets a moment to leave.
            if hub != nil { closeAt = clock.now().adding(seconds: 10) }
        }
        if let current { paired = current }
    }

    /// While no session is open, nothing of the phone's own stream waits
    /// at the relays: not what the link transmits then (its own resends
    /// are due whether or not a session is open), and not a text that was
    /// handed to the hub while a session was open and that no relay has
    /// accepted when the session ends (the connections went, a new
    /// session is being opened, a wipe was announced). Published then, a
    /// text would be answered while the link cannot use the answer (the
    /// assistant says what it did with a text once), and after a wipe it
    /// would leave the phone after its chat was erased. The link transmits
    /// every unanswered item again when the next session opens.
    ///
    /// This runs after every operation (`upkeep`), and the hub makes a
    /// wrap only at a turn, which is a later operation: a publish that is
    /// taken back here never left.
    ///
    /// "What waits" is every copy the hub still holds: the tickets, and
    /// what a relay was handed and has not answered, also when the ticket
    /// is gone because another relay said OK (such a copy is transmitted
    /// once more by the relay's session after it asked for
    /// authentication). `RelayHub.withdraw` reaches both.
    private func withhold() {
        guard let hub, !machine.isReconciled else { return }
        // (Fourth slice, round 1, R2) and every request with a secret that
        // waits in the hub: handed over under a session that has ended, it
        // must not leave before the next one is open.
        hub.withdraw { $0.rumor.tagValues("seq").first != nil || PhoneHost.carriesSecret($0) }
    }

    /// A request of the phone's that carries a secret (a key, the address a
    /// sign-in ended on): unnumbered, of the closed schema's secret classes.
    static func carriesSecret(_ transmission: Transmission) -> Bool {
        switch transmission.unnumberedControl?.requestClass {
        case .secretMutation?, .secretInquiry?: return true
        default: return false
        }
    }

    /// Erasing that is owed is local work: it needs no pairing, no relay
    /// and no session.
    private func serviceErasures() {
        guard !indeterminate, machine.mustErase else { return }
        if let eraseNotBefore, eraseNotBefore > clock.now() { return }
        run(machine.chatsToErase.map { PhoneEffect.erase($0) })
    }

    /// Reads the list of the user's requests to delete a chat, and holds
    /// back **every chat it names that is not held yet, in the same step**
    /// (`hold`). The reads that decide whether a chat may be opened, or
    /// that erase, are this one (`serviceDeletions`, `deleteChat`): what
    /// a read found is protected by that read, not by a later one that can
    /// fail. (A read that only noted "the list was read" let the chat it
    /// named be opened when the next read failed: Codex, round 3, RR1.) A
    /// chat that is held already is left as it is: it stays held until a
    /// pass of `serviceDeletions` has erased it and released its duty.
    /// (`refreshShelf` reads the list only to leave those chats out of
    /// what is shown: no duty reaches the store but through `deleteChat`,
    /// which holds, or was there when the app started, which the first
    /// read here finds before any chat is opened.)
    private func readOwed() -> Stored<[String]> {
        let read = chat.owed()
        if case .value(let owed) = read {
            for assistant in owed where !owedDeletions.contains(where: { LinkText.same($0, assistant) }) { hold(assistant) }
        }
        return read
    }

    /// Decide anew on every attempt, including a duty found on launch.
    /// Neither an unreadable pairing nor a placeholder device key proves
    /// that the old stream has ended. Leave the deletion owed in that case.
    private func eraseLocalChat(_ assistant: String) throws {
        guard !indeterminate else { throw Refusal.unreadable }
        if machine.currentPhase == .paired, machine.assistant?.hex == assistant {
            guard hasKey, let scope, let file = LinkFileProbe.read(files.load(.app), includeUpdates: true),
                  file.have == machine.storedThrough, file.items.count == machine.unanswered else {
                throw Refusal.unreadable
            }
            try chat.eraseChat(continuing: scope, file: file)
        } else {
            try chat.erase(assistant: assistant)
        }
    }

    /// The user's own requests to delete a chat: local work too, done at
    /// once and tried again after a failure, in this run or the next.
    private func serviceDeletions() {
        if !wanted.isEmpty {
            // Requests whose record is not known to be on the disk: when
            // the list can be read, one that is not in it is written
            // again (it is the user's request, of this run); one whose
            // write fails again stays here and is looked at again.
            guard case .value(let owed) = readOwed() else { return }
            wanted.removeAll { assistant in
                owed.contains(where: { LinkText.same($0, assistant) }) || (try? chat.owe(assistant: assistant)) != nil
            }
            deletionsOwed = nil
        }
        if deletionsOwed == nil {
            // (This read holds every chat it names, `readOwed`: when the
            // next read fails, what this one found stays held.)
            guard case .value(let owed) = readOwed() else { return }
            deletionsOwed = !owed.isEmpty
        }
        guard deletionsOwed == true else { return }
        if let deleteNotBefore, deleteNotBefore > clock.now() { return }
        guard case .value(let owed) = readOwed() else { return }
        var left: [String] = []
        for assistant in owed {
            // Also a deletion that was owed when the app ended: held back
            // from the first step of this run that looks at it, which is
            // before any connection is made.
            hold(assistant)
            do {
                try eraseLocalChat(assistant)
                // (Round 1, R4) part of the duty: released only after it.
                try eraseFiles(assistant: assistant)
                shelfStale = true
                // A copy of the link's file that an interrupted write
                // left behind may hold a text of that chat.
                guard sweep() else {
                    left.append(assistant)
                    continue
                }
                try chat.release(assistant: assistant)
            } catch {
                left.append(assistant)
            }
        }
        // What is still owed stays held back (and what is not known to be
        // recorded yet); a chat that is done is read again by the next
        // `loadChat` (it is empty).
        owedDeletions = left + wanted.filter { assistant in !left.contains(where: { LinkText.same($0, assistant) }) }
        deletionsOwed = !left.isEmpty
        if !left.isEmpty {
            if deleteFailures == 0 { report(.problem("a chat the user deleted could not be erased yet")) }
            deleteFailures += 1
            deleteNotBefore = LinkTime(milliseconds: clock.now().milliseconds + wait(afterFailures: deleteFailures))
        } else {
            deleteFailures = 0
            deleteNotBefore = nil
        }
    }

    /// The pairing of this moment says which wipe generation its
    /// assistant is in. Rows the phone kept of that assistant from an
    /// earlier generation are from before a wipe it did not see (it was
    /// not paired then): the chat store is told, once per pairing and
    /// run, and records the duty to erase them if there are any
    /// (`ChatStore.owePurge`). **Whatever chat is on the screen**: this
    /// does not wait for the shelf of that assistant to be read. A write
    /// that reported a failure is asked again (it changes nothing when the
    /// duty is there).
    private func notePurge() {
        guard !indeterminate, machine.currentPhase == .paired, hasKey, let scope, scope.wipe > 0, purgeNoted != scope else { return }
        if let purgeNotBefore, purgeNotBefore > clock.now() { return }
        // Whatever the write says, the list is read again.
        purgesOwed = nil
        do {
            try chat.owePurge(assistant: scope.assistant, before: scope.wipe)
            purgeNoted = scope
        } catch {
            postponePurging()
        }
    }

    private func postponePurging() {
        if purgeFailures == 0 { report(.problem("a chat from before a wipe could not be erased yet")) }
        purgeFailures += 1
        purgeNotBefore = LinkTime(milliseconds: clock.now().milliseconds + wait(afterFailures: purgeFailures))
    }

    /// Erases what the phone kept of an assistant from before a wipe it
    /// did not see: local work, with or without a pairing, in this run or
    /// the next, tried again after a failure. The duty is the store's and
    /// is released only after the rows are deleted **and** what was
    /// deleted is unreadable in the file (`erase(assistant:before:)`
    /// returned): a run that deleted the rows and ended before that finds
    /// the duty, not "nothing left to delete".
    private func servicePurges() {
        if purgesOwed == nil {
            guard case .value(let owed) = chat.purges() else { return }
            purging = owed
            purgesOwed = !owed.isEmpty
            for purge in owed { unshelve(purge) }
        }
        guard purgesOwed == true else { return }
        if let purgeNotBefore, purgeNotBefore > clock.now() { return }
        guard case .value(let owed) = chat.purges() else { return }
        var left: [Purge] = []
        for purge in owed {
            // Never shown again, done or not.
            unshelve(purge)
            // (A pairing of this moment that is itself of a generation
            // below the duty's: its rows are the live chat, and are not
            // taken from under it. The duty waits for that pairing's end.)
            if let live = scope, LinkText.same(live.assistant, purge.assistant), live.wipe < purge.before {
                left.append(purge)
                continue
            }
            do {
                try chat.erase(assistant: purge.assistant, before: purge.before)
                // (Round 1, R4) part of the duty: released only after it.
                try eraseFiles(assistant: purge.assistant, before: purge.before)
                shelfStale = true
                try chat.releasePurge(assistant: purge.assistant, before: purge.before)
            } catch {
                left.append(purge)
            }
        }
        purging = left
        purgesOwed = !left.isEmpty
        if left.isEmpty {
            purgeFailures = 0
            purgeNotBefore = nil
        } else {
            postponePurging()
        }
    }

    /// What the phone keeps of the assistant on the screen beside the chat
    /// of this pairing, read again when it may have changed: the assistant
    /// the user chose to look at, else the one of the pairing, else the
    /// most recent one a chat is kept of. Its rows are every row of that
    /// assistant that is not of the chat of this moment. A chat whose
    /// erase is owed (by the link, or by the user's own request) is not
    /// read: it is not shown again. While the storage cannot be read
    /// nothing is shown: which rows are this pairing's is not known.
    private func refreshShelf() {
        guard shelfStale else { return }
        guard !indeterminate else {
            if shelf != nil || !known.isEmpty {
                shelf = nil
                known = []
                shelfChanged = true
            }
            return
        }
        guard case .value(let stored) = chat.known(), case .value(let deleting) = chat.owed(),
              case .value(let purged) = chat.purges() else { return }
        let owed = machine.chatsToErase.map(\.hex) + deleting + wanted
        func isOwed(_ assistant: String) -> Bool { owed.contains { LinkText.same($0, assistant) } }
        let kept = stored.filter { !isOwed($0.assistant) }
        let live = scope
        if let chosen = viewing, !kept.contains(where: { $0.assistant == chosen }), live?.assistant != chosen { viewing = nil }
        var next: ChatShelf?
        if let target = viewing ?? live?.assistant ?? kept.first?.assistant {
            var rows: [ChatRow] = []
            if !isOwed(target) {
                switch chat.rows(of: target) {
                case .value(let all):
                    rows = all.filter { $0.scope != live }
                    // The computer was wiped while this phone was not
                    // paired with it: the pairing of this moment is of a
                    // later wipe generation than rows the phone kept. A
                    // wipe erases the phone's copy: they are never shown,
                    // and they are erased (`servicePurges`). Told by the
                    // pairing of this moment (before the duty could be
                    // written), and by the duty in the store (whatever
                    // the pairing: also after it ended).
                    if let live, live.assistant == target, machine.currentPhase == .paired {
                        rows.removeAll { $0.scope.wipe < live.wipe }
                    }
                    for purge in purged where LinkText.same(purge.assistant, target) {
                        rows.removeAll { $0.scope.wipe < purge.before }
                    }
                case .absent: break
                case .unreadable: return
                }
            }
            let remembered = kept.first { $0.assistant == target }?.name ?? ""
            let connected = live?.assistant == target && machine.currentPhase == .paired
            let name = live?.assistant == target && !machine.assistantName.isEmpty ? machine.assistantName : remembered
            next = ChatShelf(assistant: target, name: name, connected: connected, rows: rows)
        }
        shelfStale = false
        if next != shelf || kept != known {
            shelf = next
            known = kept
            shelfChanged = true
        }
    }

    /// Whether there may be connections. With a pairing (or one being
    /// made): only when the chat is read and its rows are settled against
    /// the link's file. Until then no session can open, no answer about an
    /// item and no entry can arrive: what a session would move is still
    /// the evidence the rows are settled from.
    private func transport() {
        guard !indeterminate else { return }
        let phase = machine.currentPhase
        // Not paired and not asking: only a request that was left over
        // has a connection (`attend`). A hub that outlived its pairing
        // closes by itself (`closeAt`).
        guard phase == .paired || phase == .pairing else {
            attend()
            return
        }
        // A request the user gave up whose end is not saved yet: no
        // connection, so it is not answered (`serviceGiveUp`).
        if phase == .pairing, let givingUp, hasKey, LinkText.same(key.publicKey.hex, givingUp) {
            retire()
            return
        }
        guard hasKey, book.loaded, !rowsUnsettled else {
            retire()
            return
        }
        // (Engine-sync slice, Codex round 1, R1) the connections follow the
        // set the link's file names, however it came to name it: a relay
        // change adopted in a save that returned `relaysChanged`, or in one
        // that was written and reported a failure (the link reloaded the
        // adopted set and returned nothing). Compared in canonical form, so
        // an unchanged set never makes a new connection. (Only here, where
        // the file was read: this function returns above while it cannot be.)
        if hub != nil {
            guard hubRelays != PhoneHost.canonical(machine.relays) else { return }
            retire()
        }
        if plug(machine.relays) {
            dialReported = false
        } else {
            if !dialReported { report(.problem("a relay of the pairing cannot be dialled")) }
            dialReported = true
        }
    }

    /// A request to be paired that was not answered when the app ended
    /// (or whose own save reported a failure after it replaced the file):
    /// the link's file names the assistant and no pairing. The link asks
    /// for nothing in this phase and takes one thing, the computer's
    /// farewell: the computer may have taken that request, and may have
    /// removed this phone since.
    private var leftover: LinkPublicKey? {
        guard !indeterminate, machine.currentPhase == .unpaired else { return nil }
        return machine.assistant
    }

    /// Listens for the farewell of a request that was left over, under
    /// that request's device key (the key in the Keychain: a new one is
    /// made only by the next pairing) and at the relays the link's file
    /// names. Only while the phone keeps a chat of that assistant: a
    /// farewell can change nothing else on this phone ("remove and erase"
    /// erases that chat; a plain removal ends the leftover). So a phone
    /// that keeps nothing of the assistant has no connection while it is
    /// not paired. It ends with the farewell, with the next pairing
    /// (another key), with "forget", and when that chat is deleted.
    private func attend() {
        guard let assistant = leftover, hasKey,
              known.contains(where: { LinkText.same($0.assistant, assistant.hex) }) else {
            if leftover == nil {
                leftoverFailures = 0
                leftoverNotBefore = nil
            }
            // A connection that was the leftover's has nothing to wait
            // for any more: it closes at the next tick at which nothing
            // waits to be published, and in ten seconds at the latest.
            // (The relays are not asked to forget the farewell's wrap:
            // such requests leave in batches, later than that. It is
            // addressed to a key no later pairing uses.)
            if hub != nil, closeAt == nil { closeAt = clock.now().adding(seconds: 10) }
            return
        }
        // (A connection that is closing, of a request that was being made
        // when the link's file was read again, closes first.)
        guard hub == nil else { return }
        if let leftoverNotBefore, leftoverNotBefore > clock.now() { return }
        if plug(machine.relays) {
            dialReported = false
        } else {
            if !dialReported { report(.problem("a relay of the pairing cannot be dialled")) }
            dialReported = true
        }
    }

    /// The session rule.
    private func drive() {
        guard hub != nil, relaysUp > 0, machine.currentPhase == .paired, !machine.mustErase, !machine.isReconciled,
              !machine.isOpeningSession, book.loaded, !rowsUnsettled else { return }
        let now = clock.now()
        if let lastSessionAt, lastSessionAt.adding(seconds: configuration.sessionSpacing) > now { return }
        begin()
    }

    private func begin() {
        lastSessionAt = clock.now()
        custody.call = .other
        let effects = machine.beginSession(now: clock.now(), entropy: &entropy)
        if machine.isOpeningSession { sessions += 1 }
        run(effects)
    }

    // MARK: The chat

    /// Reads the chat of this moment, when it is not the one in memory. A
    /// chat that cannot be read is not taken for an empty one: nothing can
    /// be sent or stored until it can be read.
    private func loadChat() {
        guard !indeterminate else { return }
        let current = scope
        if current != book.scope {
            // Another chat, or none: nothing of the one before stays in
            // memory, on the screen or as evidence. What is kept of the
            // assistant on the screen is another set of rows now.
            book.turn(to: current)
            forgetEvidence()
            shelfStale = true
        }
        guard let current, !book.loaded else { return }
        // A chat whose erase is owed is not read: what is stored under
        // this assistant is from before the wipe.
        guard !machine.chatsToErase.contains(where: { LinkText.same($0.hex, current.assistant) }) else { return }
        // The same for a chat the user asked to delete, until it is erased.
        guard !owedDeletions.contains(where: { LinkText.same($0, current.assistant) }) else { return }
        // And no chat is opened before the list of those requests was read
        // once (a request an earlier run recorded is found by reading it).
        guard deletionsOwed != nil else { return }
        // Read again, the rows are compared with the link's file again.
        if book.read() { rowsUnsettled = true }
    }

    private func forgetEvidence() {
        parts = [:]
        relayOK = [:]
        custody.forget()
    }

    /// After the chat was read, or the link started from its file: every
    /// outgoing row whose state does not say what the file says is settled
    /// from the file. **Nothing is handed to the link here.**
    ///
    /// - a `draft` whose item the file holds: the link took it (`queued`);
    /// - a `draft` the file does not hold: it never was in the file (an
    ///   item leaves the file only after its row says what became of it,
    ///   `LinkCustody`). It is shown as not sent; a tap sends it, unless it
    ///   is a file or the text of a file that didn't leave either;
    /// - a `queued` row the file does not hold: that cannot come from this
    ///   app's own order of writes, so nothing is known about it. It is
    ///   shown as not known, never as received, and never sent again by
    ///   itself;
    /// - a row "not sent" whose item the file holds: "try again" handed it
    ///   to the link and the row's change was not saved. It is on its way
    ///   (`queued`), not to be sent again. The same for a row "not known"
    ///   whose (new) item the file holds: "send again" did that.
    ///
    /// When the file cannot be told (`LinkFileProbe` gives nothing), nothing
    /// is concluded, the rows stay as they are, and there is no connection.
    private func settleRows() {
        guard rowsUnsettled, !indeterminate, book.loaded else { return }
        guard machine.currentPhase == .paired else {
            // A pairing that is being made has no rows yet.
            if machine.currentPhase == .pairing { rowsUnsettled = false }
            return
        }
        // The first pass imports recoverable build-6 controls before the
        // session can consume them. Retry a failed migration like a failed
        // read of the link file, keeping transport closed in the meantime.
        guard let file = LinkFileProbe.read(files.load(.app), includeUpdates: true) else { return }
        if hasKey, let scope {
            do { try chat.updateRequests.reconcileUpdates(file, scope: scope, adding: nil) }
            catch { return }
        }
        let waiting = Set(file.items.map(\.itemID))
        rowsUnsettled = false
        let withoutFile = Set(book.rows.filter {
            $0.kind == .file && ($0.state == .draft || $0.state == .refused) && !waiting.contains($0.itemID)
        }.compactMap { FileInfo.decoded($0.text)?.of })
        for row in book.rows where row.direction == .outgoing {
            let held = waiting.contains(row.itemID)
            switch row.state {
            case .draft:
                let alone = row.kind == .file || withoutFile.contains(row.itemID)
                book.note(row.itemID, held ? .queued : .refused, code: held ? nil : alone ? ChatRow.notUploaded : ChatRow.unsent)
            case .queued:
                if !held { book.note(row.itemID, .unknown, code: nil) }
            case .refused where row.code == ChatRow.unsent:
                if held { book.note(row.itemID, .queued, code: nil) }
            case .unknown where row.code == nil:
                // "Send again" gave the row a new item, the link took it,
                // and the row's change was not saved: it is on its way.
                if held { book.note(row.itemID, .queued, code: nil) }
            default:
                break
            }
        }
    }

    // MARK: Settings, Status and Stop (the computer's stage S8)

    /// The chat the requests belong to: the chat of this moment while the
    /// phone is paired, none otherwise.
    private var deskScope: ChatScope? { machine.currentPhase == .paired ? scope : nil }

    /// Puts the desk on the chat of this moment (another chat, or none,
    /// drops what was asked in the one before). Not while the chat is not
    /// known: what is asked waits, unseen, until it is. Always true (so it
    /// can stand in a `where` clause, before the desk is read there).
    @discardableResult
    private func deskTurn() -> Bool {
        if !indeterminate { desk.turn(to: deskScope) }
        return true
    }

    /// The user asked the computer for something from Settings or Status:
    /// a command of the computer's closed table, a route change, or Stop.
    /// `tag`: the interface's name for the press, which the report carries
    /// back with what came of it. `scope`: the chat the screen showed; a
    /// request is never asked in another one (a wipe, a removal, a new
    /// pairing since). False: it was not asked at all (not paired, the chat
    /// not known, another chat, the request not a valid one); a request
    /// the link could not take is reported as not sent.
    ///
    /// (Fourth slice) `secret`: an API key or the address a sign-in ended
    /// on, for the request that carries one (`ProviderAsk.secretRule`). It
    /// is used to build the message here and nowhere else: the book keeps the
    /// request without it. **A request with a secret, and a question that is
    /// answered once, are handed to the link only while a session is open
    /// and a relay is up**: otherwise they are "not sent", and nothing of
    /// them left the phone (plan §3.9; Codex's answer 11: nothing secret
    /// waits for a connection, and the user is told at once).
    @discardableResult
    func ask(_ ask: RemoteDesk.Ask, secret: PhoneSecret? = nil, tag: UUID, scope expected: ChatScope?) -> Bool {
        guard !stopped else { return false }
        defer { publish() }
        guard !indeterminate else { return false }
        deskTurn()
        guard hasKey, let scope = deskScope, expected == scope, desk.scope == scope else { return false }
        let id: String
        if case .command(let command) = ask, let admission = command.admissionID {
            guard command.line != nil, !desk.records.contains(where: { $0.id == admission }) else { return false }
            id = admission
        } else {
            id = LinkHex.encode(entropy.nextBytes(8))
        }
        let message: ControlMessage?
        var kept = ask
        var needsSession = false
        switch ask {
        case .command(let command):
            guard secret == nil, !command.unifiedUpgrade || desk.hasSeenUpdates else { return false }
            message = command.line.flatMap { try? ControlMessage(.command, [.init("id", .string(id)), .init("line", .string($0))]) }
        case .route(let change):
            guard secret == nil else { return false }
            if case .host(let value) = change.change {
                // (Host picker, plan §10.1) a host press is built here, at
                // the moment it is sent, from the authoritative reading of
                // this chat, never from the document the screen showed; and
                // not at all without one, while a host change waits, after
                // the page's budget is spent, or for a company the matching
                // listing did not offer.
                guard let built = desk.hostRoute(value) else { return false }
                kept = .route(built)
                message = built.message(id: id)
            } else {
                message = change.message(id: id)
            }
        case .stop:
            guard secret == nil else { return false }
            message = try? ControlMessage(.stop, [.init("id", .string(id))])
        case .provider(var provider):
            message = provider.message(id: id, secret: secret)
            provider.keyed = secret != nil
            provider.lastFour = provider.keyed && provider.secretIsKey ? secret?.lastFour : nil
            kept = .provider(provider)
            needsSession = secret != nil || provider.isInquiry
        }
        guard let message else { return false }
        // Classify before the link can save or transmit, including a save
        // that throws after reaching disk. Never queue an unmarked upgrade.
        let update = PhoneCommand.excludesReplyFromChat(message)
        if update {
            guard let file = LinkFileProbe.read(files.load(.app), includeUpdates: true) else { return false }
            do { try chat.updateRequests.reconcileUpdates(file, scope: scope, adding: id) }
            catch { return false }
        }
        let now = clock.now()
        if needsSession, !(machine.isReconciled && relaysUp > 0 && hub != nil) {
            desk.asked(kept, id: id, tag: tag, now: now.milliseconds, sent: false)
            return true
        }
        custody.call = .other
        do {
            let effects = try machine.request(message, now: now)
            desk.asked(kept, id: id, tag: tag, now: now.milliseconds, sent: true)
            run(effects)
        } catch LinkFailure.storage {
            // (Round 1, R1) the save reported a failure: BrigliaLink read the
            // file back and may hold the request all the same (it then sends
            // it). Not "not sent" unless the file proves it.
            custody.call = .other
            switch LinkFileProbe.waitingItemIDs(in: machine.currentStorage) {
            case let held? where held.contains(where: { LinkText.same($0, id) }):
                desk.asked(kept, id: id, tag: tag, now: now.milliseconds, phase: .waiting)
            case .some:
                if update { reconcileUpdates(scope) }
                desk.asked(kept, id: id, tag: tag, now: now.milliseconds, phase: .notSent)
            case nil:
                desk.asked(kept, id: id, tag: tag, now: now.milliseconds, phase: .unsure)
            }
        } catch {
            // Refused before anything was saved (not paired, an erase owed,
            // too many requests, too large): it never leaves the phone.
            if update { reconcileUpdates(scope) }
            desk.asked(kept, id: id, tag: tag, now: now.milliseconds, sent: false)
        }
        upkeep()
        return true
    }

    /// The screen wants `state` (Status or Settings opened, or open and
    /// looking again): read it at the next moment a session allows.
    func refreshState(scope expected: ChatScope?) {
        guard !stopped else { return }
        defer { publish() }
        guard !indeterminate else { return }
        deskTurn()
        guard let scope = deskScope, expected == scope else { return }
        desk.wantsState = true
        upkeep()
    }

    /// After every operation: the desk follows the chat of this moment, and
    /// `state` is asked for when it is wanted and a session is open. A
    /// session that opened since the last look is a reason to read it again
    /// (after a restart of Briglia, a lost connection, a new pairing: an
    /// answer lost while relays reconnected is never waited for).
    private func serviceDesk() {
        guard !indeterminate else { return }
        deskTurn()
        defer { serviceOperations() }
        // (Round 1, R1) a request whose save was not known: the link's file
        // says, as soon as it can be read.
        if desk.records.contains(where: { $0.phase == .unsure }), let held = LinkFileProbe.waitingItemIDs(in: machine.currentStorage) {
            desk.settleUnsure(waiting: held)
        }
        desk.expireInquiries(now: clock.now().milliseconds)
        desk.expireTask(now: clock.now().milliseconds)
        let reconciled = machine.isReconciled && deskScope != nil
        if reconciled, !wasReconciled { desk.wantsState = true }
        // (Host picker) the budget's clock resumes (round-1 finding 2).
        if reconciled, !wasReconciled { desk.hostSessionOpened(now: clock.now().milliseconds) }
        // (Host picker) nothing read in a session that closed keeps
        // authority (round-1 finding 1).
        if !reconciled, wasReconciled { desk.hostSessionClosed(now: clock.now().milliseconds) }
        wasReconciled = reconciled
        guard reconciled, !machine.mustErase, hub != nil, relaysUp > 0 else { return }
        let now = clock.now()
        let inFront = presenceWanted == "active"
        if inFront { desk.judgeSilence(now: now.milliseconds) }
        // (Host picker) the Hosted by page's loop: what is missing is asked.
        desk.hostTick(now: now.milliseconds)
        if desk.shouldAsk(now: now.milliseconds) {
            let id = LinkHex.encode(entropy.nextBytes(8))
            if let message = try? desk.stateGet(id: id) {
                custody.call = .other
                if let effects = try? machine.request(message, now: now) {
                    desk.asking(id, now: now.milliseconds)
                    run(effects)
                }
            }
        } else if desk.shouldAskTask(now: now.milliseconds, inFront: inFront) {
            let id = LinkHex.encode(entropy.nextBytes(8))
            custody.call = .other
            if let message = try? desk.stateGet(id: id, sections: ["status"]),
               let effects = try? machine.request(message, now: now) {
                desk.askingTask(id, now: now.milliseconds)
                run(effects)
            }
        }
        // (Host picker) the listing form: exactly `["hosts"]` and the
        // provider `openrouter`, an inquiry the computer answers in its own
        // task (an older computer answers its ordinary section).
        if desk.shouldAskListing(now: now.milliseconds) {
            let id = LinkHex.encode(entropy.nextBytes(8))
            guard let message = try? ControlMessage(.stateGet, [
                .init("id", .string(id)), .init("sections", .array([.string("hosts")])), .init("provider", .string("openrouter")),
            ]) else { return }
            custody.call = .other
            guard let effects = try? machine.request(message, now: now) else { return }
            desk.askingListing(id, now: now.milliseconds)
            run(effects)
        }
    }

    /// (Host picker) the Hosted by page opened or closed in `expected`.
    func hostPicker(open: Bool, scope expected: ChatScope?) {
        guard !stopped else { return }
        defer { publish() }
        guard !indeterminate else { return }
        deskTurn()
        guard let scope = deskScope, expected == scope else { return }
        desk.hostPicker(open: open)
        upkeep()
    }

    /// (Host picker) Try again: a new budget and one fresh round.
    func hostRetry(scope expected: ChatScope?) {
        guard !stopped else { return }
        defer { publish() }
        guard !indeterminate else { return }
        deskTurn()
        guard let scope = deskScope, expected == scope else { return }
        desk.hostRetry()
        upkeep()
    }

    // MARK: Delivery supervision, the phone's side (engine-sync slice; the CLI's S11)

    /// Whether the app is in front, said once in every session (the
    /// computer keeps it in memory only, and a new session may be with a
    /// computer that started again). The link is already reconciled when
    /// its sync is queued. Wait for the matching socket handoff before
    /// making the ephemeral notice. No relay or assistant reply is needed.
    private func servicePresence() {
        guard let wanted = presenceWanted, !indeterminate, machine.currentPhase == .paired, machine.isReconciled,
              let hub, relaysUp > 0, hub.presenceSaid != wanted else { return }
        let now = clock.now()
        guard hub.preparePresence(wanted, now: now) else { return }
        custody.call = .other
        guard let effects = try? machine.presence(wanted, now: now) else {
            counted["presenceRefused", default: 0] += 1
            return
        }
        run(effects)
        if hub.presenceSaid == wanted { counted["presenceSaid", default: 0] += 1 }
    }

    /// (The phone's own route for the assistant of this pairing, for its
    /// notifications.) Only after this computer said in this session that it
    /// takes one: an older one refuses a registration that carries it.
    private var pushRoute: PushRoute? {
        guard routeDiscovery.supported, let assistant = machine.assistant else { return nil }
        return configuration.pushRoutes?.route(for: assistant.hex)
    }

    /// The push address of this moment, registered once with the pairing of
    /// this moment (a numbered request: the link keeps it in its file and
    /// sends it again until the computer answers). Only in a reconciled
    /// session, and never while an erase is owed.
    private func servicePush() {
        guard !indeterminate else { return }
        // (Codex round 1, R4) an address whose capability has ended by this
        // host's clock (it may reach the host late) is forgotten, never sent.
        if let ends = pushToken?.expires, ends.timeIntervalSince1970 * 1000 <= Double(clock.now().milliseconds) {
            pushToken = nil
            counted["pushExpired", default: 0] += 1
        }
        let pairing = machine.currentPhase == .paired && hasKey ? machine.assistant.map { key.publicKey.hex + "/" + $0.hex } : nil
        // A wipe on the computer takes away what still waited for its answer:
        // a registration among it is made again.
        if pushWipe != machine.wipeGeneration, push.waitingID != nil { push.follow(pairing: nil, token: nil) }
        pushWipe = machine.wipeGeneration
        push.follow(pairing: pairing, token: pairing == nil ? nil : pushToken)
        let now = clock.now()
        // A registration whose save was not known: the link's file says, as
        // soon as it can be read.
        if case .unsure = push.phase, let held = LinkFileProbe.waitingItemIDs(in: machine.currentStorage) {
            push.settleUnsure(waiting: held, now: now.milliseconds)
        }
        // Every session asks anew whether the computer takes a route.
        if !machine.isReconciled { routeDiscovery = PushRouteDiscovery() }
        guard let token = push.token, deskScope != nil, machine.isReconciled, !machine.mustErase,
              hub != nil, relaysUp > 0 else { return }
        if configuration.pushRoutes != nil, push.takesRoute, let inquiry = routeDiscovery.next(now: now.milliseconds) {
            custody.call = .other
            if let effects = try? machine.request(inquiry, now: now) { run(effects) }
        }
        if push.takesRoute, let route = pushRoute { push.upgrade(to: route) }
        guard push.due(now: now.milliseconds), configuration.pushRoutes == nil || !routeDiscovery.awaited else { return }
        let id = LinkHex.encode(entropy.nextBytes(8))
        var fields: [LinkJSON.Member] = [
            .init("id", .string(id)), .init("token", .string(token.token)), .init("capability", .string(token.capability)),
            .init("environment", .string(token.environment)),
        ]
        let route = pushRoute
        if let route { fields.append(.init("notification_route", .string(route.hex))) }
        guard let message = try? ControlMessage(.pushRegister, fields) else {
            push.notSent(now: now.milliseconds)
            return
        }
        push.submitting(route)
        custody.call = .other
        do {
            let effects = try machine.request(message, now: now)
            push.asked(id)
            counted["pushAsked", default: 0] += 1
            run(effects)
        } catch LinkFailure.storage {
            // As a request of the desk (round 1, R1): the save reported a
            // failure and BrigliaLink read the file back; it may hold the
            // registration all the same. Not "not sent" unless the file says so.
            custody.call = .other
            switch LinkFileProbe.waitingItemIDs(in: machine.currentStorage) {
            case let held? where held.contains(where: { LinkText.same($0, id) }):
                push.asked(id)
            case .some:
                push.notSent(now: now.milliseconds)
            case nil:
                push.unsure(id)
            }
        } catch {
            // Refused before anything was saved: it never left the phone.
            push.notSent(now: now.milliseconds)
        }
    }

    // MARK: Effects

    private func run(_ effects: [PhoneEffect]) {
        reconcile()
        if !machine.isReconciled { closeOperations() }
        var queue = effects
        while !queue.isEmpty {
            // The link's file stopped being readable: what the link said
            // before is void. Nothing of it is transmitted, stored, erased
            // or reported; the file, when it can be read, says what is owed.
            guard !indeterminate else {
                suspend()
                return
            }
            switch queue.removeFirst() {
            case .transmit(let transmission):
                // Which parts of which text the link transmits: what a
                // relay must have said OK to before the text is "sent".
                // (What the link transmits of the phone's own stream while
                // no session is open does not reach a relay: the hub makes
                // a wrap only at its next turn, and `withhold` has taken
                // the publish back by then.)
                if let itemID = transmission.rumor.tagValues("mid").first, let number = transmission.rumor.tagValues("seq").first,
                   book.outgoing(itemID) != nil {
                    parts[itemID, default: []].insert(number)
                }
                if !transmission.rumor.tagValues("seq").isEmpty { desk.sent(now: clock.now().milliseconds) }
                // (Fourth slice, round 1, R2) a request that carries a secret
                // leaves only while a session is open and a relay is up: at
                // its first sending and at every one of BrigliaLink's resends
                // (the link resends it on its own schedule, `tickItems`,
                // session or not). One that is not handed over now is sent
                // again by the link at its next resend, or expires.
                if !(machine.isReconciled && relaysUp > 0), PhoneHost.carriesSecret(transmission) {
                    counted["secretHeldBack", default: 0] += 1
                    continue
                }
                hub?.transmit(transmission, now: clock.now())
            case .show(let entry):
                loadChat()
                do {
                    guard let scope, book.loaded, book.scope == scope else { throw Refusal.storage }
                    try storeEntry(entry, scope: scope)
                } catch {
                    // Not stored, so not acknowledged. The link has moved
                    // past the entry in memory: it starts again from its
                    // file, and the session that follows brings the entry
                    // again.
                    report(.problem("an entry could not be stored"))
                    custody.call = .other
                    queue = machine.start()
                    closeOperations()
                    continue
                }
                custody.call = .other
                // (Fifth slice) a file is acknowledged only once it is kept:
                // the acknowledgement (cumulative) stops below the oldest file
                // still being fetched, and later entries wait for it.
                if let scope {
                    if shownScope != scope {
                        shownScope = scope
                        shownThrough = 0
                    }
                    // (Round 1, R1) everything before this entry, all of its
                    // parts included, is below what was shown before it.
                    let before = shownThrough
                    shownThrough = max(shownThrough, entry.number)
                    switch entry.body {
                    case .file(let description):
                        receive(entry, description: description, inline: nil, scope: scope, holdAt: before)
                    case .inlineFile(let description, let base64):
                        receive(entry, description: description, inline: base64, scope: scope, holdAt: before)
                    default:
                        break
                    }
                }
                queue += acknowledgement()
                deskTurn()
                switch entry.body {
                case .control(let message) where Self.operationReply(message):
                    // Already handled before advancing the cumulative position.
                    break
                case .control(let message) where message.type == .result && push.took(result: message, now: clock.now().milliseconds):
                    // (Engine-sync slice) the answer to the push registration:
                    // stored as every result is, read by nobody's screen.
                    counted["pushAnswered", default: 0] += 1
                case .control(let message) where message.type == .result || message.type == .providerResult:
                    // Only the screen that asked shows a request's answer.
                    // (Round 1, note) any result asks for a new reading, one
                    // this run asked about or not (after a restart the book
                    // does not remember it, and it changed something).
                    desk.took(result: message, now: clock.now().milliseconds)
                    desk.wantsState = true
                case .chat where entry.role != .user:
                    // Briglia wrote: what it is doing may have changed.
                    desk.wantsState = true
                default:
                    break
                }
            case .outcome(let itemID, let word, let ok, let code, _) where push.waitingID.map({ LinkText.same($0, itemID) }) == true:
                // (Engine-sync slice) about the push registration.
                _ = push.took(outcome: itemID, state: word, ok: ok, code: code, now: clock.now().milliseconds)
            case .outcome(let itemID, let word, let ok, let code, _) where deskTurn() && desk.records.contains(where: { LinkText.same($0.id, itemID) }):
                // About a request of the chat of this moment.
                if desk.took(outcome: itemID, state: word, ok: ok, code: code, now: clock.now().milliseconds) { desk.wantsState = true }
            case .outcome(let itemID, let word, _, _, _) where itemID.hasPrefix("ao.") &&
                (LinkText.same(word, "uncertain") || LinkText.same(word, "refused")):
                takeUncertainty(itemID)
            case .outcome(let itemID, _, _, _, _):
                // What became of the item is in its row already: the
                // link's file let it go only after the row was written
                // (`LinkCustody`). An answer that settles nothing changes
                // nothing. What is left is this run's evidence.
                if book.outgoing(itemID).map({ $0.state != .queued && $0.state != .draft }) == true {
                    parts[itemID] = nil
                    relayOK[itemID] = nil
                }
            case .erase(let assistant):
                // Owed: what the host holds of that chat beside the live
                // one is not shown from this moment, done or not.
                unshelve(assistant.hex)
                if let eraseNotBefore, eraseNotBefore > clock.now() { continue }
                // (At a wipe the pairing stands. What was typed before it
                // does not wait at the relays any more: a wipe is learned
                // in a session's hello, and what waited was withdrawn when
                // that session began to open, `withhold`.)
                dropStaleReceiving()
                do {
                    try chat.erase(assistant: assistant.hex)
                    // (Round 1, R4) the files go with the chat, or the duty
                    // stays: the link is told the chat is gone only after both.
                    try eraseFiles(assistant: assistant.hex)
                } catch {
                    report(.problem("a chat could not be erased"))
                    postponeErasing()
                    continue
                }
                if book.scope.map({ LinkText.same($0.assistant, assistant.hex) }) == true { book.emptied() }
                forgetEvidence()
                shelfStale = true
                // A copy of the link's file an interrupted write left
                // behind holds queued text too: it goes with the chat.
                guard sweep() else {
                    postponeErasing()
                    continue
                }
                custody.call = .other
                queue += machine.erased(assistant, now: clock.now(), entropy: &entropy)
                if machine.chatsToErase.contains(where: { LinkText.same($0.hex, assistant.hex) }) {
                    // The chat is gone and the link could not write that
                    // down: the duty stays, and is done again later.
                    postponeErasing()
                } else {
                    eraseFailures = 0
                    eraseNotBefore = nil
                }
            case .lost:
                // The notice is in the chat already: the link's file moved
                // its position only after it was stored (`LinkCustody`).
                break
            case .paired, .unpaired:
                reconcile()
                // Connected or not: what is kept is shown differently.
                shelfStale = true
                // (Round 1, R3) work of a chat that is not this one any more
                // ends here, not at the next tick.
                dropStaleReceiving()
            case .notice(let message):
                deskTurn()
                switch message.type {
                case .state where message.requestID?.hasPrefix("pr.") == true:
                    routeDiscovery.take(message, now: clock.now().milliseconds)
                case .state where message.has("grant"):
                    takeGrant(message)
                case .state:
                    if takeDiscovery(message) { break }
                    // (Host picker) the listing first: routed by its id to
                    // the listing slot, never taken as the document.
                    if desk.took(listing: message) {
                        counted["hostListingTaken", default: 0] += 1
                    } else if !desk.took(state: message, now: clock.now().milliseconds) {
                        // Taken only as the answer to a `state_get` of this chat.
                        counted["remoteStateDropped", default: 0] += 1
                    }
                case .stateChanged:
                    // The computer's settings changed: read them again.
                    invalidateOperations()
                    desk.wantsState = true
                case .status:
                    // Sent since 0.2.87. "thinking" is work too.
                    if let word = message.text("state") { desk.took(working: word != "idle", now: clock.now().milliseconds) }
                default:
                    break
                }
            case .counted(let counter):
                counted[counter.rawValue, default: 0] += 1
            case .relaysChanged:
                // (Engine-sync slice, the CLI's S11, plan §4.5) the assistant's
                // new relay set is in the link's file: the link adopted it in
                // the save that stored the `relays` entry announcing it (its
                // row is a `control` row, shown as nothing). The connections
                // follow it now, as the CLI's own phone does
                // (`PhoneSimulator`, `.relaysChanged`): the hub ends, and with
                // it the session, and the set the link's file names is dialled;
                // the session opened there carries the acknowledgement in its
                // `sync` (the old connections may not have delivered it before
                // they ended). (Codex round 1, R1) That is `transport`'s
                // comparison at the next look, the one way the connections
                // follow the file: it also covers an adopting save that was
                // written and reported a failure, which returns no effect. A
                // set this build may not dial is dialled not at all and
                // reported as a pairing's ("a relay of the pairing cannot be
                // dialled").
                relaysAdopted += 1
            }
        }
    }

    // MARK: Files received (fifth slice)

    private func receive(_ entry: ShownEntry, description: DirectMessage.FileDescription, inline: String?, scope: ChatScope, holdAt: Int64) {
        let localID = PhoneHost.localID(of: entry, scope: scope)
        let key = ReceiveKey(scope: scope, number: entry.number)
        guard receiving[key] == nil else { return }
        // (Round 2, RR4) a row that already says the file was not received
        // (its code is read back from the chat's store with the row): that
        // decision is settled, and a copy of the entry does not reopen it.
        // A code that is not there (never written, or not readable) is not
        // known: the file is fetched again.
        if let row = book.rows.first(where: { $0.direction == .incoming && $0.localID == localID }),
           let code = row.code, code.hasPrefix("unreceived-") {
            return
        }
        var record = Receiving(
            scope: scope, localID: localID, description: description, inline: inline, sentAt: entry.sentAt.milliseconds,
            holdAt: min(holdAt, entry.number - 1))
        // Kept before a restart and not acknowledged then. (Round 2, RR2) Its
        // name being there is not its durability: it is settled first (its
        // folder flushed); until that succeeds it is held, and only the
        // settling is tried again.
        if configuration.files.vault.has(scope: scope, id: localID) {
            if (try? configuration.files.vault.settle(scope: scope, id: localID)) != nil { return }
            record.settleOnly = true
            receiving[key] = record
            filesUnsaved.insert(localID)
            notNow(key)
            return
        }
        receiving[key] = record
        serviceFiles()
    }

    /// The position to acknowledge: every stored entry before the oldest
    /// file still being fetched (before its first part).
    private func acknowledgement() -> [PhoneEffect] {
        guard let scope, shownScope == scope else { return [] }
        let held = receiving.filter { $0.key.scope == scope }.values.map(\.holdAt).min()
        let through = min(shownThrough, held ?? shownThrough)
        guard through > 0 else { return [] }
        do {
            let effects = try machine.stored(through: through, now: clock.now())
            if let pending = updateReply, pending.scope == scope, pending.number <= machine.storedThrough {
                reconcileUpdates(scope)
                updateReply = nil
            }
            acknowledgementOwed = false
            return effects
        } catch LinkFailure.storage {
            // (Round 1, R2) not written: the link's file keeps the old
            // position, and a copy of the entry the computer sends again
            // only repeats that one. Written again at the next tick.
            acknowledgementOwed = true
            return []
        } catch {
            // Not paired any more, or past what the link delivered: nothing
            // is owed of this chat's position.
            acknowledgementOwed = false
            return []
        }
    }

    /// (Round 1, R2) at every tick, a position that could not be written.
    private func serviceAcknowledgement() {
        guard acknowledgementOwed, !indeterminate else { return }
        custody.call = .other
        run(acknowledgement())
    }

    /// (Round 1, R3) work of a chat that is not the chat of this moment is
    /// nobody's: its stream is gone with that chat. Dropped at every change
    /// of chat, and a fetch that answers afterwards finds nothing.
    private func dropStaleReceiving() {
        receiving = receiving.filter { $0.key.scope == scope }
    }

    /// Starts the fetches that are due (one per file at a time).
    private func serviceFiles() {
        dropStaleReceiving()
        let now = clock.now()
        let blossom = configuration.files.blossom
        let generation = fetchGeneration
        for (key, file) in receiving where !file.inFlight && (file.notBefore.map { now >= $0 } ?? true) {
            if file.settleOnly {
                // (Round 2, RR2) the bytes are in the vault: only their
                // durability is tried again, on the same backoff.
                settleKept(key)
                continue
            }
            receiving[key]?.inFlight = true
            let description = file.description
            let inline = file.inline
            let token = file.token
            Task { [weak self] in
                let outcome = await FileFetch.fetch(description, inline: inline, blossom: blossom)
                await self?.fetched(key, token: token, localID: file.localID, outcome: outcome, generation: generation)
            }
        }
    }

    /// (Round 2, RR2) a file whose name is in the vault: settled (its folder
    /// flushed) now, then acknowledged; else tried again on the backoff.
    private func settleKept(_ key: ReceiveKey) {
        guard let file = receiving[key], file.scope == scope else { return }
        defer { publish() }
        do {
            try configuration.files.vault.settle(scope: file.scope, id: file.localID)
        } catch {
            notNow(key)
            return
        }
        receiving[key] = nil
        filesUnsaved.remove(file.localID)
        filesSettled += 1
        custody.call = .other
        run(acknowledgement())
    }

    private func fetched(_ key: ReceiveKey, token: UUID, localID: String, outcome: FileFetch.Outcome, generation: Int) {
        guard !stopped, generation == fetchGeneration else { return }
        dropStaleReceiving()
        // (Round 1, R3) of the chat of this moment, and still wanted: else
        // nothing of it is kept, written or acknowledged. (Round 2, RR1) And
        // the very record that started this fetch, not a later one under the
        // same key.
        guard let file = receiving[key], file.token == token, file.localID == localID, file.scope == scope else { return }
        defer { publish() }
        // (Round 2, RR1) its row must still be there (a "Delete this chat"
        // with the pairing standing empties the chat): else the work ends
        // here, nothing is kept or written.
        loadChat()
        if book.loaded, book.scope == file.scope, !book.rows.contains(where: { $0.direction == .incoming && $0.localID == localID }) {
            receiving[key] = nil
            filesUnsaved.remove(localID)
            run(acknowledgement())
            return
        }
        switch outcome {
        case .kept(let bytes):
            do {
                guard book.loaded, book.scope == file.scope else { throw Refusal.storage }
                try configuration.files.vault.keep(bytes, scope: file.scope, id: localID)
            } catch {
                report(.problem("a file could not be kept"))
                // (Round 2, RR2) shown as "not saved yet" while it is tried again.
                filesUnsaved.insert(localID)
                notNow(key)
                return
            }
        case .giveUp(let reason):
            do {
                loadChat()
                guard book.loaded, book.scope == file.scope else { throw Refusal.storage }
                try book.markIncoming(localID, code: "unreceived-" + reason)
            } catch {
                notNow(key)
                return
            }
        case .notNow:
            // The computer deletes its uploads 72 hours on, and uploads a
            // file again only while it still owes it. An hour after that,
            // the phone stops trying: the row says it was not received, and
            // it is acknowledged (a product rule: the file may still exist
            // somewhere, the phone no longer waits for it). The row's code is
            // written before the acknowledgement, so a copy of the entry
            // that comes again finds it settled (`receive` is not reopened:
            // the row is there, and the stored code stays).
            guard clock.now().milliseconds - file.sentAt > FileUpload.sweepMilliseconds + 3_600_000 else {
                notNow(key)
                return
            }
            do {
                loadChat()
                guard book.loaded, book.scope == file.scope else { throw Refusal.storage }
                try book.markIncoming(localID, code: "unreceived-expired")
            } catch {
                notNow(key)
                return
            }
        }
        receiving[key] = nil
        filesUnsaved.remove(localID)
        filesSettled += 1
        custody.call = .other
        run(acknowledgement())
    }

    private func notNow(_ key: ReceiveKey) {
        guard var file = receiving[key] else { return }
        let steps = configuration.files.fetchRetryMilliseconds
        file.notBefore = LinkTime(milliseconds: clock.now().milliseconds + steps[min(file.failures, steps.count - 1)])
        file.failures += 1
        file.inFlight = false
        receiving[key] = file
    }

    /// The files of an erased chat leave the vault with it. Throws when
    /// they did not: the caller's duty (the link's, the store's) stays.
    private func eraseFiles(assistant: String, before: Int64? = nil) throws {
        try configuration.files.vault.erase(assistant: assistant, before: before)
    }

    static func localID(of entry: ShownEntry, scope: ChatScope) -> String {
        StableID.make("in", scope.assistant, scope.device, String(scope.wipe), String(entry.number))
    }

    /// Cleanup may lag a failed read/write. Startup and the next update
    /// both retry it against the durable positions before admitting work.
    private func reconcileUpdates(_ scope: ChatScope) {
        guard let file = LinkFileProbe.read(files.load(.app)) else { return }
        try? chat.updateRequests.reconcileUpdates(file, scope: scope, adding: nil)
    }

    private func storeEntry(_ entry: ShownEntry, scope: ChatScope) throws {
        if case .control(let message) = entry.body, Self.operationReply(message) {
            try takeReceipt(message)
            return
        }
        // Keep the marker across redelivery if the cumulative acknowledgement
        // is delayed or fails. A failed lookup follows the usual replay path.
        if case .control(let result) = entry.body, result.type == .result, let id = result.requestID,
           try chat.updateRequests.recordUpdateReply(id, number: entry.number, scope: scope) {
            updateReply = ReceiveKey(scope: scope, number: entry.number)
            return
        }
        try book.append(Self.row(of: entry, scope: scope))
    }

    private static func row(of entry: ShownEntry, scope: ChatScope) -> ChatRow {
        let kind: ChatRow.Kind
        let text: String
        switch entry.body {
        case .chat(let chat):
            kind = .text
            text = chat
        case .file(let description), .inlineFile(let description, _):
            // (Fifth slice) what to show of it; the bytes go to the vault
            // once kept (`fetched`), and the row says when they never came.
            kind = .file
            text = FileInfo(
                name: entry.fileName ?? "file", mime: description.mimeType, kind: entry.fileClass?.rawValue,
                size: description.encryptedSize.map { max(0, $0 - Int64(BlobCipher.tagBytes)) }).encoded
        case .control(let message):
            kind = .control
            text = message.encoded()
        }
        return ChatRow(
            localID: localID(of: entry, scope: scope), scope: scope,
            direction: .incoming, number: entry.number, itemID: entry.messageID,
            role: entry.role?.rawValue ?? LinkEnvelope.Role.assistant.rawValue, kind: kind, text: text,
            sentAt: entry.sentAt.milliseconds, state: .shown, code: nil)
    }
}

// MARK: Authenticated assistant operations

extension PhoneHost {
    private var journalOwner: AssistantJournal.Owner? {
        guard configuration.assistantDiscovery, !stopped, hasKey, !indeterminate, !machine.mustErase,
              machine.device == key.publicKey, let pairing = machine.pairingGeneration,
              let scope = deskScope, book.scope == scope, book.loaded else { return nil }
        return AssistantJournal.Owner(scope: scope, pairing: pairing)
    }

    private var operationOwner: AssistantJournal.Owner? {
        guard machine.isReconciled, hub != nil, relaysUp > 0, let owner = journalOwner,
              owner.pairing == sessionPairing else { return nil }
        return owner
    }

    private func current(_ access: AssistantDesk.Access) -> Bool {
        operationOwner == access.owner && desk.operations.report.access == access
    }

    private func closeOperations() {
        enrollment?.intent.cancel()
        enrollment = nil
        lastOutstanding = nil
        askedAgain = false
        desk.operations.close()
    }

    /// Asks again. What is on the screen stays until the answer is there.
    private func invalidateOperations() {
        guard let owner = desk.operations.report.access?.owner else { return }
        guard operationOwner == owner else { return closeOperations() }
        enrollment?.intent.cancel()
        enrollment = nil
        lastOutstanding = nil
        desk.operations.refresh()
    }

    private func serviceOperations() {
        guard configuration.assistantDiscovery else { return }
        guard let owner = journalOwner, let store = chat.assistantOperations else {
            closeOperations()
            return
        }
        if desk.operations.journal?.owner != owner {
            closeOperations()
            guard let saved = try? store.assistantJournal(owner) else { return }
            desk.operations.restore(saved)
        }
        guard operationOwner == owner else {
            closeOperations()
            return
        }
        if desk.operations.report.access == nil { desk.operations.refresh() }
        let now = clock.now()
        if let attempt = enrollment, attempt.intent.cancelled || now >= attempt.deadline ||
            (attempt.first != nil && !firstKeyCurrent(attempt)) {
            attempt.intent.cancel()
            endEnrollment(attempt.intent)
        }
        for kind in AssistantDesk.Read.allCases {
            guard let request = desk.operations.next(kind, now: now.milliseconds, id: "ad." + UUID().uuidString) else { continue }
            custody.call = .other
            if let effects = try? machine.request(request, now: now) { run(effects) }
        }
        if let pending = desk.operations.journal?.pending, desk.operations.canRecover(pending),
           lastOutstanding != machine.unanswered {
            desk.operations.transportWaiting(Set(machine.unansweredItemIDs))
            lastOutstanding = machine.unanswered
        }
        if !askedAgain, enrollment == nil, let pending = desk.operations.overtaken {
            askedAgain = true
            _ = send(pending)
        }
    }

    private func takeDiscovery(_ message: ControlMessage) -> Bool {
        guard message.requestID?.hasPrefix("ad.") == true else { return false }
        if let owner = operationOwner, desk.operations.report.access?.owner == owner,
           let assistant = machine.assistant, let store = chat.assistantOperations {
            _ = desk.operations.take(message, from: assistant, now: clock.now().milliseconds, store: store)
        }
        return true
    }

    /// `asking`: nothing was done. The computer was asked again since, and
    /// only its answer can say whether the request still fits.
    enum Admission: Sendable { case admitted, refused, asking }

    /// `admitted` means locally. A transport ack, even "result" or
    /// "accepted", never substitutes for the matching numbered receipt.
    func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access,
                         ticket: PairingTicket) -> Admission {
        guard !ticket.isRevoked, !Task.isCancelled, operationOwner == access.owner,
              desk.operations.report.stands(on: access) else { return .refused }
        if desk.operations.report.unanswered(for: intent) {
            publish()
            return .asking
        }
        return admit(intent, ticket: ticket) ? .admitted : .refused
    }

    private func admit(_ intent: AssistantDesk.Intent, ticket: PairingTicket) -> Bool {
        guard let journal = desk.operations.journal, journal.owner == operationOwner else { return false }
        defer { upkeep(); publish() }
        let operation: AssistantOperation
        switch intent {
        case .refresh:
            invalidateOperations()
            return true
        case .hosts(let query):
            return desk.operations.lookup(query)
        case .submit(let proposed):
            guard enrollment == nil, journal.pending == nil, proposed.action.kind != .enroll,
                  desk.operations.report.newest != proposed.operationID, desk.operations.permits(proposed) else { return false }
            operation = proposed
        case .retry(let id):
            guard enrollment == nil, let pending = journal.pending, pending.operationID == id,
                  desk.operations.canRecover(pending),
                  Set(machine.unansweredItemIDs).isDisjoint(with: journal.attempts) else { return false }
            operation = pending
        }
        return send(operation, ticket: ticket)
    }

    private func send(_ operation: AssistantOperation, ticket: PairingTicket? = nil) -> Bool {
        let id = "ao." + UUID().uuidString
        guard let store = chat.assistantOperations, var journal = desk.operations.journal,
              let message = try? operation.request(id: id, on: machine), ticket?.isRevoked != true else { return false }
        // Write ahead of PhoneLink. A crash on either side of enqueue leaves
        // the exact operation recoverable, even if a hello drops the item.
        if journal.unsure != nil {
            journal.unsure = nil
            journal.attempts = []
        }
        journal.pending = operation
        journal.attempts.append(id)
        journal.receipt = nil
        do {
            try store.saveAssistantJournal(journal)
        } catch {
            // A failed commit may have landed. Reread before admitting more.
            desk.operations = AssistantDesk()
            return false
        }
        desk.operations.restore(journal)
        lastOutstanding = nil
        custody.call = .other
        do {
            run(try machine.request(message, now: clock.now()))
        } catch {
            // No second enqueue. The file decides whether ordinary Link
            // retransmission still owns delivery or logical retry is possible.
        }
        return true
    }

    private static func operationReply(_ message: ControlMessage) -> Bool {
        guard message.type == .providerResult || message.type == .result else { return false }
        return message.has("operation") || message.requestID?.hasPrefix("ao.") == true
    }

    /// Called only from .show, before stored(through:). Ignore foreign,
    /// mismatched and duplicate results but still advance their positions.
    private func takeReceipt(_ message: ControlMessage) throws {
        guard configuration.assistantDiscovery, message.has("operation"), let id = message.requestID,
              let assistant = machine.assistant, let epoch = machine.pairingGeneration,
              epoch == sessionPairing, let scope = deskScope else { return }
        if let attempt = enrollment, attempt.request.requestID == id {
            guard current(attempt.access), !attempt.intent.cancelled, attempt.result == nil,
                  let result = try? AssistantOperationResult(reply: message, for: attempt.request, assistant: assistant, pairing: epoch)
            else { return }
            if attempt.first != nil, result.code.ok, !acceptsFirstKey(result, for: attempt) {
                attempt.intent.cancel()
                return
            }
            if var journal = desk.operations.journal, let revision = result.revision, revision > journal.revision {
                guard let store = chat.assistantOperations else { throw AssistantJournal.Failure.invalid }
                journal.advance(to: revision)
                do { try store.saveAssistantJournal(journal) }
                catch {
                    desk.operations = AssistantDesk()
                    throw error
                }
                desk.operations.restore(journal)
            }
            enrollment?.result = result
            desk.operations.enrollment(attempt.first?.target ?? result.target, result: result)
            if result.code.ok { checkGrant() } else { attempt.intent.cancel() }
            return
        }
        // A hello may deliver buffered entries before the first desk tick.
        // Load the durable record here too. A failed read or write must take
        // the existing storeEntry failure path, leaving this position owed.
        guard let store = chat.assistantOperations else { return }
        let owner = AssistantJournal.Owner(scope: scope, pairing: epoch)
        var journal = try store.assistantJournal(owner)
        guard let sent = journal.pending ?? journal.unsure, journal.attempts.contains(id),
              let request = try? sent.request(id: id, on: machine),
              let receipt = try? AssistantOperationResult(reply: message, for: request, assistant: assistant, pairing: epoch)
        else { return }
        if receipt.code == .pending { journal.deferred = sent }
        journal.pending = nil
        journal.unsure = nil
        journal.attempts = []
        journal.receipt = receipt
        journal.advance(to: receipt.revision)
        do {
            try store.saveAssistantJournal(journal)
        } catch {
            // A commit that reported failure might have landed. Force a
            // fresh read before a replay or another discovery can write.
            desk.operations = AssistantDesk()
            throw error
        }
        deskTurn()
        desk.operations.restore(journal)
        invalidateOperations()
        desk.wantsState = true
    }

    /// The computer took a request and can't say what became of it, for
    /// example because it was restarted in between, or it refused it without
    /// a result. No answer is coming any more, so nothing waits for one: its
    /// list says what is true now.
    private func takeUncertainty(_ id: String) {
        guard configuration.assistantDiscovery, let epoch = machine.pairingGeneration,
              epoch == sessionPairing, let scope = deskScope, let store = chat.assistantOperations else { return }
        if let attempt = enrollment, attempt.request.requestID == id {
            guard attempt.result == nil else { return }
            attempt.intent.cancel()
            endEnrollment(attempt.intent)
        } else {
            // An earlier attempt says nothing about the newest one.
            guard var journal = try? store.assistantJournal(.init(scope: scope, pairing: epoch)),
                  let pending = journal.pending, journal.attempts.last == id else { return }
            journal.pending = nil
            journal.unsure = pending
            do {
                try store.saveAssistantJournal(journal)
            } catch {
                // It may have landed. The next turn reads it again.
                desk.operations = AssistantDesk()
                return
            }
            deskTurn()
            desk.operations.restore(journal)
        }
        invalidateOperations()
        desk.wantsState = true
    }
}

/// Shared cancellation fence across the two host actors. Only a wake-up
/// travels through this stream. Both halves of a grant stay on the main link.
final class EnrollmentIntent: Sendable {
    private struct State: Sendable {
        var keyed = false
        var firstKey = false
        var draining = false
        weak var destination: PhoneHost?
        var cancelled = false
        var expiry: (@Sendable () -> Bool)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let drain = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    fileprivate var events: AsyncStream<Void> { signal.stream }
    fileprivate func ready() { signal.continuation.yield(()) }
    // Keep an intent used for ordinary keyed enrollment out of this
    // one-shot exchange, and never let another reader take its wake-up.
    fileprivate func claim(firstKey: Bool) -> Bool {
        state.withLock {
            guard !$0.firstKey, !$0.cancelled, !firstKey || !$0.keyed else { return false }
            if firstKey { $0.firstKey = true } else { $0.keyed = true }
            return true
        }
    }

    fileprivate func expire(at deadline: LinkTime, clock: any LinkClock) {
        state.withLock { $0.expiry = { clock.now() >= deadline } }
    }

    // A withdrawn attempt must not wait for an unrelated job on the extra.
    // The queued marker holds only a continuation, never the grant or host.
    @MainActor
    func waitForDrain(of front: ChatFront) async -> Bool {
        let admitted = state.withLock {
            guard $0.firstKey, !$0.draining, !$0.cancelled, $0.expiry != nil else { return false }
            $0.draining = true
            return true
        }
        guard admitted, !cancelled, !Task.isCancelled else { return false }
        let continuation = drain.continuation
        front.onHost { _ in
            continuation.yield(())
            continuation.finish()
        }
        var iterator = drain.stream.makeAsyncIterator()
        guard await iterator.next() != nil, !cancelled, !Task.isCancelled else { return false }
        let host = front.host
        state.withLock { $0.destination = host }
        return true
    }

    fileprivate func drained(_ host: PhoneHost) -> Bool { state.withLock { $0.destination === host } }

    var cancelled: Bool {
        let current = state.withLock { $0 }
        return current.cancelled || current.expiry?() == true
    }
    func cancel() {
        state.withLock { $0.cancelled = true }
        signal.continuation.finish()
        drain.continuation.finish()
    }
}

extension PhoneHost {
    private final class Reservation: Sendable, CustomReflectable {
        var customMirror: Mirror { Mirror(self, children: [:]) }
        let intent: EnrollmentIntent
        let assistant: LinkPublicKey
        let key: LinkSecretKey

        init(_ intent: EnrollmentIntent, assistant: LinkPublicKey, key: LinkSecretKey) {
            self.intent = intent
            self.assistant = assistant
            self.key = key
        }

        var live: Bool { !intent.cancelled && !Task.isCancelled }
    }

    private struct FirstKey: CustomReflectable {
        var customMirror: Mirror { Mirror(self, children: [:]) }
        let target: AssistantIdentity
        let directory: ComputerDirectory
        let session: UUID
        let device: LinkPublicKey
        var resolving = false
    }

    private struct Enrollment: CustomReflectable {
        var customMirror: Mirror { Mirror(self, children: [:]) }
        let intent: EnrollmentIntent
        let access: AssistantDesk.Access
        let request: ControlMessage
        let deadline: LinkTime
        var first: FirstKey?
        var result: AssistantOperationResult?
        var grant: ControlMessage?
    }

    private func reserve(_ assistant: LinkPublicKey, intent: EnrollmentIntent) -> Reservation? {
        guard configuration.slot == .additional(assistant), !stopped, !indeterminate, !machine.mustErase,
              machine.currentPhase == .unpaired, givingUp == nil, !intent.cancelled, !Task.isCancelled,
              reservedDevice?.intent.cancelled != false else { return nil }
        let reservation = Reservation(intent, assistant: assistant, key: LinkSecretKey.generate(entropy: &entropy))
        reservedDevice = reservation
        return reservation
    }

    private func eligible(_ reservation: Reservation) -> Bool {
        reservedDevice === reservation && reservation.live &&
            configuration.slot == .additional(reservation.assistant) && !stopped && !indeterminate &&
            !machine.mustErase && machine.currentPhase == .unpaired && givingUp == nil
    }

    private func redeem(_ offer: PairingOffer, with reservation: Reservation, target: AssistantIdentity,
                        computer: LinkPublicKey) -> Bool {
        guard eligible(reservation), offer.assistant == reservation.assistant, target.key == offer.assistant,
              let store = chat.assistantOperations else { return false }
        do { try store.bindAssistant(target, computer: computer, device: reservation.key.publicKey) }
        catch { return false }
        defer { publish() }
        guard let device = try? pair(offer: offer, reservation: reservation) else { return false }
        guard reservation.live else {
            giveUp(device: device)
            return false
        }
        return true
    }

    private func takeGrant(_ message: ControlMessage) {
        guard let attempt = enrollment, current(attempt.access), !attempt.intent.cancelled,
              attempt.request.requestID == message.requestID, clock.now() < attempt.deadline,
              let assistant = machine.assistant, let epoch = machine.pairingGeneration,
              let json = message.value("grant")?.member("result"),
              let claimed = try? AssistantOperationResult(json: json),
              let offer = try? AssistantEnrollment.offer(in: message, for: attempt.request, result: claimed,
                                                         main: assistant, pairing: epoch, now: clock.now()) else { return }
        // An early grant is only a candidate, never proof of settlement.
        if attempt.first != nil {
            guard attempt.first?.resolving == false, attempt.grant == nil else { return }
            guard acceptsFirstKey(claimed, for: attempt) else { attempt.intent.cancel(); return }
            attempt.intent.expire(at: min(attempt.deadline, LinkTime(seconds: offer.expiresAt)), clock: clock)
        }
        if let result = attempt.result, result != claimed {
            if attempt.first != nil { attempt.intent.cancel() }
            return
        }
        enrollment?.grant = message
        checkGrant()
    }

    private func matchedOffer(_ attempt: Enrollment) -> PairingOffer? {
        guard enrollment?.intent === attempt.intent, current(attempt.access), !attempt.intent.cancelled,
              let result = attempt.result, let grant = attempt.grant,
              let main = machine.assistant, let epoch = machine.pairingGeneration, clock.now() < attempt.deadline,
              let operation = try? AssistantOperation(request: attempt.request, assistant: main, pairing: epoch),
              desk.operations.permits(operation) else { return nil }
        return try? AssistantEnrollment.offer(in: grant, for: attempt.request, result: result,
                                             main: main, pairing: epoch, now: clock.now())
    }

    private func checkGrant() {
        guard let attempt = enrollment, attempt.result != nil, attempt.grant != nil else { return }
        guard matchedOffer(attempt) != nil else {
            if attempt.first != nil { attempt.intent.cancel() }
            return
        }
        attempt.intent.ready()
    }

    private func endEnrollment(_ intent: EnrollmentIntent) {
        guard let attempt = enrollment, attempt.intent === intent else { return }
        enrollment = nil
        let basis = attempt.first?.directory.revision ?? desk.operations.report.directory?.revision ?? 0
        if let revision = attempt.result?.revision, revision > basis {
            invalidateOperations()
        }
        desk.operations.enrollment(nil, result: attempt.result)
    }

    private func firstKeyCurrent(_ attempt: Enrollment) -> Bool {
        guard let first = attempt.first, current(attempt.access), confirmedBinding == first.session,
              desk.operations.report.directory == first.directory,
              desk.operations.journal?.revision == first.directory.revision else { return false }
        return true
    }

    // The wire codec also permits newer enrollment revisions. A first
    // binding needs the exact reading and a key unused throughout that roster.
    private func acceptsFirstKey(_ result: AssistantOperationResult, for attempt: Enrollment) -> Bool {
        guard let first = attempt.first, firstKeyCurrent(attempt),
              result.code == .applied, result.computer == first.directory.computer,
              result.revision == first.directory.revision, result.target.id == first.target.id,
              result.target.generation == first.target.generation, let resolved = result.target.key,
              !first.directory.entries.contains(where: { $0.identity.key == resolved }),
              !known.contains(where: { $0.assistant == resolved.hex }),
              (try? LinkAssociation(computer: result.computer, mainPhone: machine.device,
                                    mainPairing: attempt.access.owner.pairing, target: result.target,
                                    device: first.device)) != nil else { return false }
        return true
    }

    private func unchangedMain(_ access: AssistantDesk.Access) -> Bool {
        guard let journal = desk.operations.journal, journal.owner == access.owner,
              let store = chat.assistantOperations, (try? store.assistantJournal(access.owner)) == journal,
              case .value(let stored) = keys.load(), stored.publicKey == machine.device else { return false }
        let saved = savedDocument()
        return saved.currentPhase == .paired && saved.assistant == machine.assistant &&
            saved.pairingGeneration == access.owner.pairing && saved.wipeGeneration == access.owner.scope.wipe &&
            !saved.mustErase && saved.storedThrough == machine.storedThrough
    }

    private func firstKeyProof(_ intent: EnrollmentIntent) -> (result: AssistantOperationResult, offer: PairingOffer)? {
        guard !Task.isCancelled, let attempt = enrollment, attempt.intent === intent,
              let result = attempt.result, acceptsFirstKey(result, for: attempt),
              unchangedMain(attempt.access), let offer = matchedOffer(attempt) else { return nil }
        return (result, offer)
    }

    // Recheck the matched exchange on the main host before waiting on a
    // destination. The offer stays here and is checked again after the wait.
    func permitsFirstKeyDrain(_ result: AssistantOperationResult, intent: EnrollmentIntent) -> Bool {
        enrollment?.first?.resolving == true && firstKeyProof(intent)?.result == result
    }

    private func finishEnrollment(_ intent: EnrollmentIntent, handedOff: Bool) {
        if !handedOff { intent.cancel() }
        if enrollment?.intent === intent {
            endEnrollment(intent)
            publish()
        }
    }

    /// The router owns exclusion and withdrawal. On the extra actor require
    /// an already prepared, unused slot, including its empty link document.
    /// No suspension between checking vacancy, binding and ordinary pairing.
    private func redeemFirstKey(_ offer: PairingOffer, with reservation: Reservation,
                                result: AssistantOperationResult) -> Bool {
        guard reservation.intent.drained(self), configuration.slot == .additional(offer.assistant), configuration.assistantDiscovery,
              !stopped, !indeterminate, !hasKey, machine.currentPhase == .unpaired,
              machine.assistant == nil, !machine.mustErase, !sweepOwed, givingUp == nil,
              removedRequest == nil, unresolvedFarewell == nil, reservedDevice?.intent.cancelled != false,
              wanted.isEmpty, deletionsOwed == false, purgesOwed == false, !shelfStale,
              admitted(offer.relays) != nil, reservation.live,
              case .absent = keys.load(), case .value(let kept) = chat.known(), kept.isEmpty,
              case .value(let rows) = chat.rows(of: offer.assistant.hex), rows.isEmpty,
              case .value(let owed) = chat.owed(), owed.isEmpty,
              case .value(let purges) = chat.purges(), purges.isEmpty else { return false }
        let saved = savedDocument()
        guard saved.currentPhase == .unpaired, saved.assistant == nil, !saved.mustErase,
              saved.unanswered == 0, offer.expiresAt > clock.now().seconds else { return false }
        reservedDevice = reservation
        return redeem(offer, with: reservation, target: result.target, computer: result.computer)
    }

    /// Keep the one fresh device in this call until both authenticated
    /// channels agree. Only the public receipt crosses to the resolver.
    /// The returned device identifies a pending request for giveUp only.
    func enrollFirstKey(_ target: AssistantIdentity, using access: AssistantDesk.Access, intent: EnrollmentIntent,
                        resolve: @MainActor @Sendable (AssistantOperationResult) async -> PhoneHost?) async -> String? {
        guard intent.claim(firstKey: true) else { return nil }
        return await withTaskCancellationHandler {
            var handedOff = false
            defer { finishEnrollment(intent, handedOff: handedOff) }
            let report = desk.operations.report
            guard !Task.isCancelled, !intent.cancelled, current(access), let session = confirmedBinding,
                  enrollment == nil, let directory = report.directory,
                  report.enrollmentResult?.code != .stale, report.enrollmentResult?.code != .conflict,
                  directory.entries.first?.state == .working || directory.entries.first?.state == .free,
                  directory.computer == machine.assistant, !target.isMain, target.key == nil,
                  directory.entries.contains(where: { $0.identity == target && ($0.state == .working || $0.state == .free) }),
                  desk.operations.journal?.revision == directory.revision, unchangedMain(access) else { return nil }
            let device = LinkSecretKey.generate(entropy: &entropy)
            let first = FirstKey(target: target, directory: directory, session: session, device: device.publicKey)
            guard device.publicKey != machine.device,
                  !directory.entries.contains(where: { $0.identity.key == device.publicKey }),
                  sendEnrollment(target, device: device.publicKey, directory: directory,
                                 access: access, intent: intent, first: first) else { return nil }
            var events = intent.events.makeAsyncIterator()
            guard await events.next() != nil, let result = firstKeyProof(intent)?.result else { return nil }
            enrollment?.first?.resolving = true
            guard let extra = await resolve(result), extra !== self,
                  let proof = firstKeyProof(intent), proof.result == result else { return nil }
            enrollment?.grant = nil
            let reservation = Reservation(intent, assistant: proof.offer.assistant, key: device)
            guard await extra.redeemFirstKey(proof.offer, with: reservation, result: result) else { return nil }
            guard let live = enrollment, live.intent === intent, firstKeyCurrent(live), unchangedMain(access),
                  let store = chat.assistantOperations, reservation.live else {
                await extra.giveUp(device: device.publicKey.hex)
                return nil
            }
            do {
                try desk.operations.pinFirstKey(result, store: store)
            } catch {
                // A failed journal write may have landed. Retire this
                // reading and require a durable reread before any retry.
                closeOperations()
                desk.operations = AssistantDesk()
                publish()
                await extra.giveUp(device: device.publicKey.hex)
                return nil
            }
            guard reservation.live else {
                await extra.giveUp(device: device.publicKey.hex)
                return nil
            }
            handedOff = true
            return device.publicKey.hex
        } onCancel: { intent.cancel() }
    }

    private func sendEnrollment(_ target: AssistantIdentity, device: LinkPublicKey, directory: ComputerDirectory,
                                access: AssistantDesk.Access, intent: EnrollmentIntent, first: FirstKey? = nil) -> Bool {
        guard !intent.cancelled, !Task.isCancelled, current(access), enrollment == nil,
              desk.operations.journal?.pending == nil,
              target.key.map({ connectedSinceScan?.contains($0.hex) == false }) ?? true,
              let operation = try? AssistantOperation(operationID: UUID().uuidString, computer: directory.computer,
                                                     target: target, revision: directory.revision,
                                                     action: .enroll(device: device)),
              desk.operations.permits(operation),
              let request = try? operation.request(id: "ao." + UUID().uuidString, on: machine) else { return false }
        let now = clock.now()
        enrollment = Enrollment(intent: intent, access: access, request: request, deadline: now.adding(seconds: 60), first: first)
        desk.operations.enrollment(target)
        custody.call = .other
        do {
            run(try machine.request(request, now: now))
        } catch {
            upkeep()
            return false
        }
        upkeep()
        publish()
        return true
    }

    /// Returns true only for handoff to the normal pairing flow. The extra
    /// becomes a connected link through its own pair_ok and session.
    func enrollAssistant(_ target: AssistantIdentity, using access: AssistantDesk.Access,
                         into extra: PhoneHost, intent: EnrollmentIntent) async -> Bool {
        guard intent.claim(firstKey: false) else { return false }
        return await withTaskCancellationHandler {
            var handedOff = false
            defer { finishEnrollment(intent, handedOff: handedOff) }
            guard !intent.cancelled, !Task.isCancelled, current(access), !target.isMain, let key = target.key,
                  enrollment == nil, desk.operations.journal?.pending == nil,
                  let directory = desk.operations.report.directory,
                  directory.entries.contains(where: { $0.identity == target }),
                  let reservation = await extra.reserve(key, intent: intent) else { return false }
            guard sendEnrollment(target, device: reservation.key.publicKey, directory: directory,
                                 access: access, intent: intent) else { return false }
            var events = intent.events.makeAsyncIterator()
            guard await events.next() != nil, !intent.cancelled, !Task.isCancelled, current(access),
                  let attempt = enrollment, attempt.intent === intent, let offer = matchedOffer(attempt) else { return false }
            enrollment?.grant = nil
            let handed = await extra.redeem(offer, with: reservation, target: target, computer: directory.computer)
            guard !intent.cancelled, !Task.isCancelled, current(access), enrollment?.intent === intent else {
                if handed { await extra.giveUp(device: reservation.key.publicKey.hex) }
                return false
            }
            handedOff = handed
            return handed
        } onCancel: {
            intent.cancel()
        }
    }
}
