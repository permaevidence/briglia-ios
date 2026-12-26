import BrigliaLink
import Foundation

/// The interface's side of the chat, without the interface's types: what
/// the host reported last, and what the interface holds that is not in the
/// chat (the text in the composer that was not sent yet, a text that could
/// not be written to the chat, the app's own word about something it
/// cannot send yet).
///
/// **Everything held here belongs to one chat** (`ChatScope`: the
/// assistant, the pairing, the wipe generation), the one it was made in:
///
/// - what is in the composer (a text being typed, a voice note being
///   recorded) belongs to the chat it was begun in, is sent into that chat
///   or not at all, and is emptied as soon as the host reports another
///   chat or none;
/// - a held text or notice is shown only in that chat, and is dropped as
///   soon as the host reports another chat or none (a wipe on the computer,
///   "forget", a removal, a new pairing, also with the same assistant). A
///   notice also goes when it is no longer so, or was read (`note`);
/// - a text on its way to the host carries the chat it was typed in, and
///   the host refuses it when that is not the chat of the moment it
///   arrives: before a row is written, before anything is composed. (The
///   request holds the text until the host has looked at it: what an erase
///   takes from it at once is the right to be sent, not its bytes);
/// - the answer "it could not be written" comes back with that chat too,
///   and is dropped unless that is still the chat the interface is in:
///   the chat the host reports, or, while the host does not know (its
///   storage cannot be read), the last chat it did report. A chat that was
///   left once is never come back to by not knowing;
/// - when the host is stopped, all of it ends;
/// - when the user deletes a chat on the phone, what is held and composed
///   for that assistant goes at once, and an answer "it could not be
///   written" about a text from before the deletion is not let in (the
///   chat's scope does not change with a deletion on the phone, so each
///   assistant has a count of them here: `cleared`).
///
/// So nothing typed before an erase is shown, kept or sent after it.
///
/// **What the phone keeps of pairings that ended** (`shelf`) comes with
/// the same report as the chat: rows of the assistant on the screen that
/// are not of this pairing. They are read-only. A text among them that was
/// not answered is sent again only by the user's tap, and then as a new
/// text of the chat of this moment (`PhoneHost.carry`).
///
/// It lives on one thread, the interface's (`hop` gets there); the host
/// reports from its own. `LiveLink` maps what is here to the app's types.
///
/// **A pairing that is being made belongs to the screen it is made on**
/// (`PairingTicket`): the screen holds the ticket and revokes it when it
/// closes. A code whose ticket was revoked before the host got to it is
/// not handed over (no key is saved, nothing is transmitted); a request
/// the ticket already made is given up, by that request's own device key.
///
/// **What is said about something that was not done says what is known**
/// (`Complaint`): "it was not done" only when that is known, "it is not
/// known" otherwise, and neither any longer once what the host reports
/// settles it.
final class ChatFront: @unchecked Sendable {
    /// Something shown at the end of the chat that is not a row of it.
    struct Held: Equatable {
        enum Kind: Equatable {
            /// A text that is not in the chat: "Not sent. Tap to try again".
            case unsent
            /// The app's own word.
            case notice
        }

        let id: UUID
        let scope: ChatScope
        let kind: Kind
        let text: String
        let at: Date
        /// The files in the composer that a notice is about (`note`).
        var files: Set<UUID> = []
    }

    /// What is shown under a text the user sent. Each says what is known,
    /// and no more.
    enum Mark: Equatable {
        /// Not answered by the assistant, and no relay has said it holds
        /// every part: being sent, or about to be.
        case sending
        /// The same, with no relay reachable.
        case waiting
        /// A relay said OK to a wrap of every part of it, in this run.
        case sent
        /// The computer has it: the assistant said it took it, or its
        /// counter of settled numbers has passed every part of it. (The
        /// counter is how the phone learns of it after every reconnection:
        /// the assistant says what it did with a text once, and an answer
        /// given while no session was open is not used. So this mark
        /// claims receipt, which the counter proves, and no more.)
        case received
        /// It never left the phone: a tap sends it.
        case unsent
        /// The assistant refused it.
        case refused
        /// Not known what became of it: a tap sends it again, as a new text.
        case unknown
        /// Of a pairing that ended: the user sent it again later.
        case resent
    }

    /// What the user has in the composer and has not sent: a text being
    /// typed, a voice note being recorded. It is the interface's state,
    /// kept here and not in a view, because it is the user's text like any
    /// other: it has a chat, and it goes when that chat is erased.
    struct Composing: Equatable {
        let scope: ChatScope
        var text = ""
        var recording = false
        /// (Fifth slice) files chosen to go with the text.
        var files: [OutgoingFile] = []
        /// (Media slice) "Full quality" for this message: the originals go
        /// instead of the compressed copies. Off by default; it goes with
        /// the composer (sent, emptied, or its chat erased).
        var fullQuality = false
    }

    typealias Hop = @Sendable (@escaping @Sendable () -> Void) -> Void

    let host: PhoneHost
    private let work = SerialTasks()
    private let hop: Hop
    private(set) var snapshot = PhoneHost.Snapshot()
    /// (Build 5) the host has said its state at least once: before that, the
    /// snapshot is the empty default, not "no pairing".
    private(set) var hasReported = false
    /// (Build 5, Codex round 2, finding 6) texts and files handed to the host's
    /// queue that it has not taken yet (sealing, storing): something is still to
    /// go, though no report says so yet (`LiveLink`'s extra time behind).
    private(set) var sendsInFlight = 0
    /// Files handed to the host that it has not answered for yet, by their
    /// ids in the composer.
    private(set) var filesLeaving: Set<UUID> = []
    /// The host answered for these files: stored in the chat (true), or not taken.
    var onFilesAnswered: (([UUID], Bool) -> Void)?

    /// (Build 5, Codex round 3, finding 6) a row of the chat on its way out
    /// that no relay has taken yet: not handed to the link (an upload), or
    /// queued in it without a relay's OK (a session still opening). The app's
    /// extra time behind waits for it.
    var awaitingRelay: Bool {
        chat.rows.contains { row in
            row.direction == .outgoing && (row.state == .draft || (row.state == .queued && !chat.relayed.contains(row.itemID)))
        }
    }
    private var chat = PhoneHost.ChatReport()
    private var held: [Held] = []
    /// Who waits for the next report of the host.
    private var updates: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// The chat the host last knew, kept while it does not know (its
    /// storage cannot be read): a text typed in that moment is held for it.
    private var lastKnown: ChatScope?
    /// What is in the composer, and the chat it was begun in. A notice about
    /// files that were in it goes with the last of them.
    private var composing: Composing? {
        didSet {
            let there = composing?.files.map(\.id) ?? []
            held.removeAll { !$0.files.isEmpty && $0.files.isDisjoint(with: there) }
        }
    }
    /// How often the user deleted the chat of an assistant on this phone,
    /// in this run: an answer about a text from before a deletion is void.
    private var cleared: [String: Int] = [:]
    /// (Media slice, Codex round 1, R2) how many times this front deleted the
    /// chat with `assistant`: the composer's place counts them.
    func deletions(of assistant: String) -> Int { cleared[assistant, default: 0] }
    /// How often a deletion of an assistant's chat was asked and the host
    /// has not answered yet: until it has, nothing of that assistant is
    /// shown, whatever report of the host from before the request is
    /// still on its way here.
    private var deleting: [String: Int] = [:]
    /// Something the user asked for and that was not done, or of which
    /// it is not known whether it was: he is told, in plain words, what
    /// is known, until he has seen it (`acknowledge`) or until what the
    /// host reports later settles it (`resolve`).
    enum Complaint: Equatable {
        /// "Forget this assistant": the pairing still stands (the end of
        /// the pairing could not be written; the link's file is as it was).
        case notForgotten(assistant: String)
        /// "Forget this assistant": not known whether the pairing stands
        /// (the storage could not be read at that moment or afterwards).
        case forgetUnknown(assistant: String)
        /// "Delete this chat": the request was not recorded (the list was
        /// read back and it is not in it): nothing was deleted, nothing
        /// is owed.
        case notDeleted(assistant: String)
        /// "Delete this chat": not known whether the request was recorded
        /// (its write reported a failure and the list cannot be read).
        /// The chat is held back and the host writes the request again.
        case deleteUnknown(assistant: String)
    }

    private(set) var complaint: Complaint?
    /// The host was stopped: nothing is held, shown or taken any more.
    private(set) var ended = false
    /// Called on the interface's thread when anything here changed.
    var onChange: (() -> Void)?
    /// For the debug log: fixed sentences, never a key or a text.
    var onProblem: ((String) -> Void)?

    private final class Box: @unchecked Sendable {
        weak var front: ChatFront?
    }

    /// `make` builds the host with the closure it reports through.
    init(hop: @escaping Hop = { work in DispatchQueue.main.async(execute: work) },
         host make: (@escaping @Sendable (PhoneHost.Update) -> Void) -> PhoneHost) {
        self.hop = hop
        let box = Box()
        host = make { update in box.front?.receive(update) }
        box.front = self
    }

    /// From the host's thread to the interface's, in the order reported.
    private func receive(_ update: PhoneHost.Update) {
        hop { [weak self] in self?.apply(update) }
    }

    private func apply(_ update: PhoneHost.Update) {
        // A host that was stopped reports nothing more; whatever was on
        // its way here is void.
        guard !ended else { return }
        switch update {
        case .state(let next, let report):
            snapshot = next
            hasReported = true
            if let report { chat = report }
            // The host knows which chat this is, and it is another one
            // than what is held was made in (or none): that goes, and so
            // does what is in the composer. While the host does not know
            // (its storage cannot be read), what is held stays, unseen,
            // until it does.
            if !next.indeterminate {
                held.removeAll { $0.scope != next.scope }
                unasked.removeAll { $0.scope != next.scope }
                if composing?.scope != next.scope { composing = nil }
                lastKnown = next.scope
            }
            // A text held as not sent that is a row of the chat after all
            // (its write was not known to have reached the disk) is shown
            // once, as the row.
            let known = Set(rows.map(\.localID))
            held.removeAll { $0.kind == .unsent && known.contains($0.id.uuidString) }
            resolve()
        case .problem(let text):
            onProblem?(text)
            return
        case .ended:
            // The host's life is over, and with it this front's: nothing
            // typed for it stays in memory, and nothing that is still on
            // its way here (an answer "it was not taken") is let in.
            ended = true
            held = []
            unasked = []
            composing = nil
            complaint = nil
            deleting = [:]
            chat = PhoneHost.ChatReport()
            lastKnown = nil
            // What the host said last about its pairing and its relays is
            // not so any more: nothing is known, and nothing is shown as
            // paired or reachable by whoever still reads this front.
            snapshot = PhoneHost.Snapshot(indeterminate: true)
        }
        onChange?()
        let waiting = updates.values
        updates = [:]
        for reply in waiting { reply.resume() }
    }

    // MARK: Reading

    /// The chat on the screen; nil when there is none or it is not known.
    var scope: ChatScope? { ended || snapshot.indeterminate ? nil : snapshot.scope }

    /// The chat the interface is in: the one the host reports, or, while
    /// the host does not know (its storage cannot be read), the last one
    /// it did report. Nil when there is none. What the user types, and
    /// what comes back about a text, belongs to this chat or is dropped:
    /// "not known right now" never stands for a chat that was left before.
    var place: ChatScope? {
        if ended { return nil }
        return snapshot.indeterminate ? lastKnown : snapshot.scope
    }

    /// The rows of the chat on the screen.
    var rows: [ChatRow] {
        guard let scope, chat.scope == scope else { return [] }
        return chat.rows
    }

    /// What the phone keeps of the assistant on the screen beside the chat
    /// of this pairing: the rows of pairings that ended. Nil when there is
    /// none, when it is not known, or when the host was stopped.
    /// Nor while a deletion of that assistant's chat was asked and the
    /// host has not answered: what is in memory here may be from before.
    ///
    /// Never a row from before the wipe generation of the pairing of this
    /// moment with that assistant: the phone did not see that wipe, and
    /// what it kept from before it is erased. The host withdraws those
    /// rows itself (`PhoneHost.withdrawPreWipe`); this is said here too,
    /// so that no report on its way can show them again.
    var shelf: ChatShelf? {
        guard !ended, !snapshot.indeterminate, var shelf = chat.shelf, deleting[shelf.assistant, default: 0] == 0 else { return nil }
        if let live = snapshot.scope, snapshot.phase == .paired, live.assistant == shelf.assistant {
            shelf.rows.removeAll { $0.scope.wipe < live.wipe }
        }
        return shelf
    }

    /// The assistants the phone keeps a chat of (not one whose deletion
    /// was just asked: the host's list may be from before the request).
    var known: [KnownChat] {
        ended || snapshot.indeterminate ? [] : snapshot.known.filter { deleting[$0.assistant, default: 0] == 0 }
    }

    /// The computer removed this phone while it was still asking to be
    /// paired, and the user has not seen that yet: the assistant's name
    /// (it may be empty). The screen that said "connecting…" says this
    /// in its place; nil when there is nothing of the kind to say.
    var removal: String? { ended ? nil : snapshot.removedWhilePairing }

    /// The user has seen it (he closed the screen, or gave another code).
    func acknowledgeRemoval() {
        guard removal != nil else { return }
        onHost { host in await host.acknowledgeRemoval() }
    }

    /// The pairing with `assistant` of this moment, by its device key:
    /// what a question about that pairing is bound to. Nil when the phone
    /// is not paired with it (or that is not known).
    func pairing(with assistant: String) -> String? {
        guard let scope, snapshot.phase == .paired, scope.assistant == assistant else { return nil }
        return scope.device
    }

    /// Whether a text of the shelf that was not answered can be sent now:
    /// the phone is paired with that very assistant.
    var canSendAgain: Bool {
        guard let scope, let shelf, snapshot.phase == .paired else { return false }
        return scope.assistant == shelf.assistant
    }

    /// What is shown as the chat with `assistant`, and nothing of any
    /// other: what the phone keeps of it from pairings that ended (when
    /// that is the assistant the host read the kept rows of), then, only
    /// when the phone is paired with that very assistant, the chat of
    /// this pairing and what is held for it.
    func display(for assistant: String) -> (kept: [ChatRow], live: [ChatRow], extras: [Held]) {
        // A deletion of this chat was asked and the host has not answered
        // yet: nothing of it is shown (what is held here was dropped; the
        // rows in memory are what the host said before the request).
        guard deleting[assistant, default: 0] == 0 else { return ([], [], []) }
        var kept: [ChatRow] = []
        if let shelf, shelf.assistant == assistant { kept = shelf.rows }
        guard let scope, snapshot.phase == .paired, scope.assistant == assistant else { return (kept, [], []) }
        return (kept, rows, extras)
    }

    /// What is held for the chat on the screen.
    var extras: [Held] {
        guard let scope else { return [] }
        return held.filter { $0.scope == scope }
    }

    /// Everything held, whatever chat it is for (for tests).
    var heldCount: Int { held.count }
    /// The rows of the last chat report, whatever chat is on the screen,
    /// and what is in the composer, shown or not (for tests: what is in
    /// memory, not what is displayed).
    var keptRows: Int { chat.rows.count }
    var keptComposing: Composing? { composing }

    // MARK: The composer

    /// The text in the composer of the chat the interface is in.
    var draft: String {
        guard let composing, composing.scope == place else { return "" }
        return composing.text
    }

    /// Whether a voice note is being recorded in that chat.
    var isRecording: Bool {
        guard let composing, composing.scope == place else { return false }
        return composing.recording
    }

    /// The user typed: the composer holds `text`, for the chat the
    /// interface is in at this moment. With no chat there is no composer.
    func compose(_ text: String) {
        guard let place else {
            if composing != nil {
                composing = nil
                onChange?()
            }
            return
        }
        var next = composing?.scope == place ? composing! : Composing(scope: place)
        next.text = text
        set(next)
    }

    /// The user began, or gave up, recording a voice note.
    func record(_ on: Bool) {
        guard let place else { return }
        var next = composing?.scope == place ? composing! : Composing(scope: place)
        next.recording = on
        set(next)
    }

    /// (Fifth slice) the files chosen to go with the next message, in the
    /// chat the interface is in.
    var draftFiles: [OutgoingFile] {
        guard let composing, composing.scope == place else { return [] }
        return composing.files
    }

    /// The user chose a file to go with the next message (at most ten; a
    /// file over 50 MB is not taken, and the chat says so).
    func attach(_ file: OutgoingFile) {
        guard let place else { return }
        // (Round 1, R10) each refusal in its own words.
        guard !file.bytes.isEmpty else {
            note(NSLocalizedString("This file is empty and cannot be sent.", comment: ""))
            return
        }
        guard file.bytes.count <= BlossomClient.maximumFileBytes else {
            note(NSLocalizedString("This file is larger than 50 MB and cannot be sent.", comment: ""))
            return
        }
        var next = composing?.scope == place ? composing! : Composing(scope: place)
        guard next.files.count < 10 else { return }
        next.files.append(file)
        set(next)
    }

    func detach(_ id: UUID) {
        guard let place, var next = composing, next.scope == place else { return }
        next.files.removeAll { $0.id == id }
        set(next)
    }

    /// (Media slice) whether the next message of the chat on the screen
    /// goes with "Full quality" on.
    var draftFullQuality: Bool {
        guard let composing, composing.scope == place else { return false }
        return composing.fullQuality
    }

    /// (Media slice) the user turned "Full quality" on or off for the next
    /// message (only with files in the composer: it is the files' switch).
    func setFullQuality(_ on: Bool) {
        guard let place, var next = composing, next.scope == place, !next.files.isEmpty else { return }
        next.fullQuality = on
        set(next)
    }

    private func set(_ next: Composing) {
        var next = next
        // (Media slice) the switch is the files': without files it is off.
        if next.files.isEmpty { next.fullQuality = false }
        let value: Composing? = next.text.isEmpty && !next.recording && next.files.isEmpty ? nil : next
        guard value != composing else { return }
        composing = value
        onChange?()
    }

    /// The user sent what is in the composer. It goes into the chat it was
    /// typed in, or nowhere: a text that was typed before the chat was
    /// erased is not given the chat that came after. Nil: nothing was sent.
    ///
    /// (Media slice) each file goes as the message's switch says
    /// (`OutgoingFile.resolved`). With "Full quality" on and an original
    /// over 50 MB, nothing is sent and the chat says so, unless
    /// `compressTooLarge` (the user chose "Send compressed": those go
    /// compressed, the others as originals).
    @discardableResult
    func sendDraft(compressTooLarge: Bool = false) -> UUID? {
        guard let typed = composing, typed.scope == place, !typed.text.isEmpty || !typed.files.isEmpty else { return nil }
        if !typed.files.isEmpty {
            let chosen = typed.files.compactMap { $0.resolved(fullQuality: typed.fullQuality, compressTooLarge: compressTooLarge) }
            guard chosen.count == typed.files.count else {
                note(NSLocalizedString("At full quality, a file is larger than 50 MB and cannot be sent.", comment: ""))
                return nil
            }
            // (Fifth slice) the files, with the text as their caption: into
            // the chat they were chosen in, or nowhere.
            composing = typed.recording ? Composing(scope: typed.scope, recording: true) : nil
            sendFiles(chosen, caption: typed.text, scope: typed.scope, draft: typed)
            onChange?()
            return nil
        }
        var rest = typed
        rest.text = ""
        composing = rest.recording ? rest : nil
        guard let id = deliver(typed.text, typedIn: typed.scope) else {
            onChange?()
            return nil
        }
        return id
    }

    /// (Fifth slice) files leave the interface for the chat they were
    /// chosen in. The host's refusal is said in that chat.
    /// (Media slice) `draft`: the composer they came from (both copies and
    /// the switch), given back on a failure instead of the copies that left.
    ///
    /// (Build 5) `trailing`: a voice note recorded with the files in the
    /// composer, sent with them and after them (see `finishRecording`). On a
    /// failure it comes back with them, as a voice note kept in the composer.
    func sendFiles(_ files: [OutgoingFile], caption: String, scope origin: ChatScope, draft: Composing? = nil, trailing: OutgoingFile? = nil) {
        guard let scope, scope == origin else {
            note(NSLocalizedString("The files were not sent: the chat changed.", comment: ""))
            return
        }
        let hop = self.hop
        let given = (draft?.files ?? files) + (trailing.map { [$0] } ?? [])
        let givenFullQuality = draft?.fullQuality ?? false
        sendsInFlight += 1
        // A voice note kept in the composer goes after the files and their text.
        let named = files.filter { $0.fileClass != .voice }
        let voices = named.isEmpty ? [] : files.filter { $0.fileClass == .voice }
        let first = named.isEmpty ? files : named
        let last = voices + (trailing.map { [$0] } ?? [])
        let ids = (first + last).map(\.id)
        filesLeaving.formUnion(ids)
        let read = notices
        onHost { [weak self] host in
            // (Build 5, Codex round 2, finding 6) counted until the host has
            // taken it (its rows, in the report that comes before this hop).
            do {
                try await host.sendFiles(first, caption: caption, scope: origin, trailing: last)
                hop {
                    self?.sendsInFlight -= 1
                    self?.drop(read)
                    self?.answered(ids, taken: true)
                }
            } catch {
                let refusal = error as? PhoneHost.Refusal
                let words: String
                if refusal == .tooLarge {
                    words = (files + (trailing.map { [$0] } ?? [])).contains { $0.bytes.isEmpty }
                        ? NSLocalizedString("This file is empty and cannot be sent.", comment: "")
                        : NSLocalizedString("This file is larger than 50 MB and cannot be sent.", comment: "")
                } else if refusal == .offline {
                    words = given.allSatisfy { $0.fileClass == .voice }
                        ? NSLocalizedString("No connection. Your voice note is still here. Send it again when you're back online.", comment: "")
                        : NSLocalizedString("No connection. Your files are still here. Send them again when you're back online.", comment: "")
                } else {
                    words = NSLocalizedString("The files could not be sent. Try again.", comment: "")
                }
                // (Round 1, R7) nothing of the batch left: what the user
                // chose goes back into the composer, to be sent again with
                // one tap.
                let keep = refusal != .tooLarge
                hop {
                    self?.sendsInFlight -= 1
                    if keep { self?.restore(given, caption: caption, scope: origin, fullQuality: givenFullQuality) }
                    self?.note(words, about: refusal == .offline ? given.map(\.id) : [])
                    self?.answered(ids, taken: false)
                }
            }
        }
    }

    /// The assistant of this chat was deleted on its computer. What is in the
    /// composer becomes "Not sent" in the chat, where it can still be read,
    /// copied and opened. False: it could not be stored and is where it was.
    @MainActor
    func keepDraft() async -> Bool {
        guard let typed = composing, typed.scope == place, !typed.text.isEmpty || !typed.files.isEmpty else { return true }
        composing = nil
        onChange?()
        let files = typed.files.compactMap { $0.resolved(fullQuality: typed.fullQuality, compressTooLarge: true) }
        let text = typed.text, scope = typed.scope
        let kept = await withCheckedContinuation { (reply: CheckedContinuation<Bool, Never>) in
            onHost { host in
                reply.resume(returning: (try? await host.sendFiles(files, caption: text, scope: scope, sends: false)) != nil)
            }
        }
        if !kept { restore(typed.files, caption: text, scope: scope, fullQuality: typed.fullQuality) }
        answered(typed.files.map(\.id), taken: kept)
        return kept
    }

    private func answered(_ ids: [UUID], taken: Bool) {
        filesLeaving.subtract(ids)
        onFilesAnswered?(ids, taken)
    }

    /// (Round 1, R7) files that did not leave go back into the composer of
    /// the chat they were chosen in, before what was added there meanwhile.
    private func restore(_ files: [OutgoingFile], caption: String, scope origin: ChatScope, fullQuality: Bool = false) {
        guard let place, place == origin else { return }
        var next = composing?.scope == origin ? composing! : Composing(scope: origin)
        next.files = files + next.files
        next.text = [caption, next.text].filter { !$0.isEmpty }.joined(separator: "\n")
        next.fullQuality = fullQuality || next.fullQuality
        set(next)
    }

    /// The user finished the voice note being recorded. True: there was
    /// one in the chat the interface is in; `voice` (fifth slice), the
    /// recording, is then sent into that chat.
    ///
    /// (Build 5, owner request of 2026-12-06) with files in the composer, the
    /// voice note goes with them in one send: the files with the typed text
    /// as their caption, then the voice note (`PhoneHost.sendFiles`,
    /// `trailing`), and the composer is emptied. The files go as
    /// `sendDraft` sends them (the "Full quality" switch, `compressTooLarge`).
    /// A file too large at full quality without `compressTooLarge` (the view
    /// asks first; this is the fallback), or `voiceOnly` (the user chose to
    /// send the voice note alone): the voice note goes alone and the files
    /// and the text stay in the composer.
    @discardableResult
    func finishRecording(_ voice: OutgoingFile? = nil, compressTooLarge: Bool = false, voiceOnly: Bool = false) -> Bool {
        guard var typed = composing, typed.scope == place, typed.recording else { return false }
        typed.recording = false
        guard let voice else {
            set(typed)
            return true
        }
        var tooLarge = false
        if !typed.files.isEmpty, !voiceOnly {
            let chosen = typed.files.compactMap { $0.resolved(fullQuality: typed.fullQuality, compressTooLarge: compressTooLarge) }
            if chosen.count == typed.files.count {
                composing = nil
                sendFiles(chosen, caption: typed.text, scope: typed.scope, draft: typed, trailing: voice)
                onChange?()
                return true
            }
            tooLarge = true
        }
        set(typed)
        sendFiles([voice], caption: "", scope: typed.scope)
        // After the voice note left: its own send doesn't take this away.
        if tooLarge {
            note(NSLocalizedString("At full quality, a file is larger than 50 MB and cannot be sent.", comment: ""))
        }
        return true
    }

    func mark(of row: ChatRow) -> Mark {
        switch row.state {
        case .draft:
            return .sending
        case .queued:
            if chat.relayed.contains(row.itemID) { return .sent }
            return snapshot.relaysUp > 0 ? .sending : .waiting
        case .accepted, .settled, .shown:
            return .received
        case .refused:
            return row.code == ChatRow.unsent ? .unsent : .refused
        case .unknown:
            return .unknown
        case .resent:
            return .resent
        }
    }

    /// What is shown under a text of a pairing that ended. Its link is
    /// gone: nothing is "sending" or "waiting" any more. A text that was
    /// still on its way, whatever its row says, may or may not have
    /// reached the computer: not known.
    func archivedMark(of row: ChatRow) -> Mark {
        switch row.state {
        case .draft, .queued, .unknown:
            return .unknown
        case .accepted, .settled, .shown:
            return .received
        case .refused:
            return row.code == ChatRow.unsent ? .unsent : .refused
        case .resent:
            return .resent
        }
    }

    // MARK: Writing

    /// Runs something on the host: after its start, and after everything
    /// that was asked before.
    func onHost(_ job: @escaping @Sendable (PhoneHost) async -> Void) {
        work.add { [host] in await job(host) }
    }

    /// The user sent a text that was handed over whole at this moment (not
    /// through the composer): it belongs to the chat the interface is in
    /// now. Nil: there is no chat to send it into.
    @discardableResult
    func send(_ text: String) -> UUID? {
        guard let place else { return nil }
        return deliver(text, typedIn: place)
    }

    /// A text of the chat `origin` leaves the interface. `origin` is the
    /// chat the interface is in (the callers looked).
    private func deliver(_ text: String, typedIn origin: ChatScope) -> UUID? {
        let id = UUID()
        if let scope {
            guard scope == origin else { return nil }
            submit(text, id: id, scope: origin)
            onChange?()
            return id
        }
        // The host does not know which chat there is right now (its
        // storage cannot be read). The text is not dropped: it is held as
        // not sent for the chat there was, and is shown there if that is
        // still the chat when the host knows again.
        guard snapshot.indeterminate, origin == place else { return nil }
        held.append(Held(id: id, scope: origin, kind: .unsent, text: text, at: Date()))
        onChange?()
        return id
    }

    /// `id`: the text's id on the screen and its row's id in the chat, so
    /// that a text sent again is the same text and never a second row.
    /// `scope`: the chat it was typed in, whatever chat there is when the
    /// host gets to it.
    private func submit(_ text: String, id: UUID, scope: ChatScope) {
        let hop = self.hop
        let epoch = cleared[scope.assistant, default: 0]
        sendsInFlight += 1
        let read = notices
        onHost { [weak self] host in
            do {
                try await host.say(text, scope: scope, localID: id.uuidString)
                hop {
                    self?.sendsInFlight -= 1
                    self?.drop(read)
                }
            } catch {
                // One hop: the count and the refusal together (what the
                // interface hears of a refused text is one thing).
                hop {
                    self?.sendsInFlight -= 1
                    self?.unsent(text, id: id, scope: scope, epoch: epoch)
                }
            }
        }
    }

    /// The host did not take the text: it stays on the screen as not sent,
    /// in the chat it was typed in and nowhere else.
    private func unsent(_ text: String, id: UUID, scope: ChatScope, epoch: Int) {
        // The user deleted that chat on the phone since the text was
        // typed: it went with the chat.
        guard epoch == cleared[scope.assistant, default: 0] else { return }
        // The chat the interface is in is another one by now (a wipe, a
        // forgotten or a new pairing since the text was typed), or the
        // host was stopped: the text went with its chat. While the host
        // does not know which chat there is, that chat is the last one it
        // reported, and no other: a text of a chat that was left before
        // the host stopped knowing does not come back through that door.
        // (`place` is nil for a front whose host was stopped.)
        guard place == scope else { return }
        // It is a row of that chat after all: shown once, as the row.
        if chat.scope == scope, chat.rows.contains(where: { $0.localID == id.uuidString }) { return }
        guard !held.contains(where: { $0.id == id }) else { return }
        held.append(Held(id: id, scope: scope, kind: .unsent, text: text, at: Date()))
        onChange?()
    }

    /// The user tapped a text to send it again.
    func retry(_ id: UUID) {
        // A text of a pairing that ended: sent as a new text of the chat
        // of this moment, when that is a chat with the same assistant.
        if let shelf, shelf.rows.contains(where: { $0.localID == id.uuidString }) {
            guard canSendAgain, let scope else { return }
            // (Build 5, Codex round 3) counted as a send until the host took it.
            let hop = self.hop
            sendsInFlight += 1
            onHost { [weak self] host in
                defer { hop { self?.sendsInFlight -= 1 } }
                try? await host.carry(localID: id.uuidString, scope: scope)
            }
            return
        }
        guard let scope else { return }
        if let index = held.firstIndex(where: { $0.id == id && $0.kind == .unsent }) {
            let item = held.remove(at: index)
            onChange?()
            // Sent into the chat it was typed in, or not at all.
            guard item.scope == scope else { return }
            submit(item.text, id: id, scope: scope)
            return
        }
        let hop = self.hop
        sendsInFlight += 1
        onHost { [weak self] host in
            defer { hop { self?.sendsInFlight -= 1 } }
            try? await host.retry(localID: id.uuidString, scope: scope)
        }
    }

    /// The app's own word at the end of the chat on the screen. The same word
    /// stands there once.
    ///
    /// `files`: it says that these are still in the composer, so it stands
    /// only while one of them is there (`composing`). Every other word stands
    /// until the host took something the user sent after it (`drop`).
    func note(_ text: String, about files: [UUID] = []) {
        guard let scope else { return }
        var about = Set(files)
        guard about.isEmpty || !about.isDisjoint(with: draftFiles.map(\.id)) else { return }
        held.removeAll {
            guard $0.kind == .notice, $0.scope == scope, $0.text == text else { return false }
            about.formUnion($0.files)
            return true
        }
        held.append(Held(id: UUID(), scope: scope, kind: .notice, text: text, at: Date(), files: about))
        onChange?()
    }

    /// The notices that stand there now, without those about files in the
    /// composer. They go when the host has taken what the user is sending
    /// now. One that is said meanwhile was not read yet, and stays.
    private var notices: Set<UUID> {
        Set(held.filter { $0.kind == .notice && $0.files.isEmpty }.map(\.id))
    }

    private func drop(_ read: Set<UUID>) {
        guard held.contains(where: { read.contains($0.id) }) else { return }
        held.removeAll { read.contains($0.id) }
        onChange?()
    }

    /// "Forget this assistant": the one on the screen, in the chat on the
    /// screen (when it is known). `done` (on the interface's thread): what
    /// it came to.
    ///
    /// A forget that did not end the pairing is said (`complaint`): the
    /// screen that asked has closed by then, and the assistant would just
    /// still be there.
    ///
    /// `device`: the pairing the user meant, by its device key, when the
    /// question was asked about one (`pairing(with:)` at the moment the
    /// question was opened): another pairing with the same assistant,
    /// made since, is left alone.
    ///
    /// `erase`: the pairing's end and the erase of the chat are one request
    /// ("Remove this computer" with its chats).
    func forget(assistant: String, device: String? = nil, erase: Bool = false,
                done: (@Sendable (PhoneHost.Forgetting) -> Void)? = nil) {
        let scope = self.scope
        let hop = self.hop
        onHost { [weak self] host in
            let result = await host.forget(expected: assistant, scope: scope, device: device, erase: erase)
            // The host's report of what it came to is on its way to the
            // interface's thread before this is (it reports before it
            // returns): the snapshot is the one after the forget.
            hop {
                self?.forgot(assistant, result)
                done?(result)
            }
        }
    }

    private func forgot(_ assistant: String, _ result: PhoneHost.Forgetting) {
        guard !ended, result != .ended else { return }
        // What is said is what is known. The host knows (the snapshot is
        // the one after the forget): paired with that assistant, the
        // pairing stands; not paired with it (it was removed on the
        // computer meanwhile, the request was for a pairing that is gone,
        // or the save took effect after all), there is nothing to say.
        // The host does not know (its storage cannot be read): that is
        // what is said, until it knows (`resolve`).
        complaint = .forgetUnknown(assistant: assistant)
        resolve()
        onChange?()
    }

    /// A complaint follows what the host reports: one that said "not
    /// known" becomes "not done" or goes when the host knows; one that
    /// said "not done" goes when it is no longer so (the phone was removed
    /// on the computer meanwhile; the chat was erased).
    private func resolve() {
        guard let said = complaint, !snapshot.indeterminate else { return }
        func paired(with assistant: String) -> Bool { snapshot.phase == .paired && snapshot.assistant == assistant }
        func kept(_ assistant: String) -> Bool { snapshot.known.contains { $0.assistant == assistant } }
        switch said {
        case .forgetUnknown(let assistant):
            complaint = paired(with: assistant) ? .notForgotten(assistant: assistant) : nil
        case .notForgotten(let assistant):
            if !paired(with: assistant) { complaint = nil }
        case .deleteUnknown(let assistant):
            // The host has the request on the disk now (it read the list
            // and found it, or wrote it again): it is being done.
            if !snapshot.unsettledDeletions.contains(assistant) { complaint = nil }
        case .notDeleted(let assistant):
            // Nothing is left of that assistant: there is no chat that
            // "was not deleted".
            if !paired(with: assistant), !kept(assistant) { complaint = nil }
        }
    }

    /// The user has seen what was not done.
    func acknowledge() {
        guard complaint != nil else { return }
        complaint = nil
        onChange?()
    }

    /// The pairing code was scanned or pasted. `done` (on the interface's
    /// thread): nil when the code was taken and the computer is being
    /// asked, or why it was not. The code holds a one-time secret: it is
    /// in this request until the host has looked at it, and nowhere else
    /// in the interface afterwards.
    ///
    /// `ticket`: the attempt's lifetime, held by the screen the code was
    /// read on. Revoked before the host gets to the code: nothing is
    /// saved or transmitted, and `done` gets `.withdrawn`. The request the
    /// host makes is written on the ticket (its device key), so that
    /// `cancel` can give up that request and no other.
    func pair(code: String, ticket: PairingTicket = PairingTicket(), done: @escaping @Sendable (PhoneHost.Refusal?) -> Void) {
        let hop = self.hop
        onHost { host in
            do {
                let device = try await host.pair(payload: code, stillWanted: { !ticket.isRevoked })
                ticket.made(device)
                hop { done(nil) }
            } catch {
                let refusal = error as? PhoneHost.Refusal ?? .storage
                hop { done(refusal) }
            }
        }
    }

    /// The screen of a pairing attempt was closed, or the user gave the
    /// attempt up: the ticket is revoked at once (a code of it that still
    /// waits for the host is not handed over), and, behind whatever was
    /// asked of the host before, the request it made, if it made one and
    /// that is still a request, is given up.
    func cancel(_ ticket: PairingTicket) {
        ticket.revoke()
        onHost { host in
            guard let device = ticket.device else { return }
            await host.giveUp(device: device)
        }
    }

    /// "Delete this chat": everything the interface holds for that
    /// assistant goes now; the host erases what is stored (and owes it
    /// from then on, should it fail).
    ///
    /// From this moment until the host has answered, nothing of that
    /// assistant is shown here (`deleting`): not what is held, and not
    /// the rows this front has from the host's reports, which may be from
    /// before the request (and a report from before it may still be on
    /// its way). What is shown afterwards is what the host says then: it
    /// drops what it holds of the chat at the request itself.
    ///
    /// `done` (on the interface's thread): whether the request is recorded.
    func delete(assistant: String, done: (@Sendable (Bool) -> Void)? = nil) {
        guard !ended else { done?(false); return }
        cleared[assistant, default: 0] += 1
        deleting[assistant, default: 0] += 1
        held.removeAll { $0.scope.assistant == assistant }
        if composing?.scope.assistant == assistant { composing = nil }
        onChange?()
        let hop = self.hop
        onHost { [weak self] host in
            var refusal: PhoneHost.Refusal?
            do {
                try await host.deleteChat(assistant: assistant)
            } catch {
                refusal = error as? PhoneHost.Refusal ?? .storage
            }
            // (The host's report of what it came to is on its way to the
            // interface's thread before this is.)
            let outcome = refusal
            hop {
                self?.deleted(assistant, outcome)
                done?(outcome == nil)
            }
        }
    }

    private func deleted(_ assistant: String, _ refusal: PhoneHost.Refusal?) {
        guard !ended else { return }
        deleting[assistant] = max(deleting[assistant, default: 0] - 1, 0)
        switch refusal {
        case nil:
            break
        case .unreadable?:
            // Not known whether the request is on the disk. Said, not
            // dropped, and not said as "it was not saved".
            complaint = .deleteUnknown(assistant: assistant)
            resolve()
        default:
            // The request was not recorded: nothing was deleted, and
            // nothing is owed. Said, not dropped.
            complaint = .notDeleted(assistant: assistant)
        }
        onChange?()
    }

    /// The user looks at another assistant the phone keeps a chat of
    /// (nil: the one of the pairing, or the most recent one).
    func view(assistant: String?) {
        onHost { host in await host.view(assistant: assistant) }
    }

    // MARK: Settings, Status and Stop

    /// What was asked of the computer in the chat on the screen, and what
    /// came of it (`RemoteDesk`): nil while the phone is not paired, while
    /// the chat is not known, or when the host's report is of another chat.
    var remote: RemoteDesk.Report? {
        guard let scope, snapshot.phase == .paired, snapshot.remote.scope == scope else { return nil }
        return snapshot.remote
    }

    /// Presses that were not asked at all (the host found no chat, or
    /// another one, or the request was not a valid one), in this run; the
    /// interface says "not sent" for them. They belong to the chat they
    /// were pressed in, like everything held here.
    private var unasked: [(tag: UUID, scope: ChatScope)] = []

    /// Whether a press was not asked at all, in the chat on the screen.
    func wasNotAsked(_ tag: UUID) -> Bool {
        guard let scope else { return false }
        return unasked.contains { $0.tag == tag && $0.scope == scope }
    }

    /// The identity of the chat on the screen, as a question opened now
    /// names it (`AssistantTarget.chat`): the assistant, the pairing and the
    /// wipe generation. Nil when there is none or it is not known.
    var chatIdentity: String? { scope.map(ChatFront.identity) }

    static func identity(_ scope: ChatScope) -> String { "\(scope.assistant):\(scope.device):\(scope.wipe)" }

    /// A press in Settings or Status: asked in the chat on the screen, or
    /// in none. Nil: there is no chat to ask in.
    ///
    /// (Round 1, R2) `expected`: the chat a question or a form was opened in
    /// (`chatIdentity` then). When the chat on the screen is another one now
    /// (a wipe, a new pairing, also with the same assistant), nothing is
    /// asked: the answer to "Restart?" never reaches a later chat.
    ///
    /// (Fourth slice) `secret`: carried to the host in this one closure and
    /// nowhere else (`PhoneSecret`).
    @discardableResult
    func ask(_ ask: RemoteDesk.Ask, secret: PhoneSecret? = nil, expected: String? = nil) -> UUID? {
        guard let scope, snapshot.phase == .paired else { return nil }
        if let expected, expected != ChatFront.identity(scope) { return nil }
        // (Fourth slice, round 1, R1) a request that could never be sent as
        // it is (a secret where none is taken, none where one is needed, or
        // the secret typed into another field) is refused here, before any
        // part of it is kept: no tag, so nothing remembers it or titles it.
        if case .provider(let provider) = ask, !provider.admits(secret) { return nil }
        if case .command(let command) = ask, command.unifiedUpgrade, command.line == nil { return nil }
        let tag = UUID()
        let hop = self.hop
        onHost { [weak self] host in
            let asked = await host.ask(ask, secret: secret, tag: tag, scope: scope)
            guard !asked else { return }
            hop {
                guard let self, !self.ended, self.place == scope else { return }
                self.unasked.append((tag, scope))
                if self.unasked.count > 16 { self.unasked.removeFirst(self.unasked.count - 16) }
                self.onChange?()
            }
        }
        return tag
    }

    /// Status or Settings is on the screen: read `state` again.
    func refreshState() {
        guard let scope else { return }
        onHost { host in await host.refreshState(scope: scope) }
    }

    /// (Host picker) the Hosted by page opened or closed.
    func hostPicker(open: Bool) {
        guard let scope else { return }
        onHost { host in await host.hostPicker(open: open, scope: scope) }
    }

    /// (Host picker) Try again on the Hosted by page.
    func hostRetry() {
        guard let scope else { return }
        onHost { host in await host.hostRetry(scope: scope) }
    }
}

/// One attempt to pair, as the screen it is made on holds it: from the
/// moment a code is read (scanned or pasted) until the phone is paired or
/// the attempt is given up. The screen revokes it when it closes; the
/// host asks it, on its own queue, before it saves a key.
///
/// Thread-safe: revoked on the interface's thread, asked on the host's.
final class PairingTicket: @unchecked Sendable {
    private let lock = NSLock()
    private var revoked = false
    private var request: String?

    init() {}

    /// The user no longer wants this pairing.
    func revoke() {
        lock.lock()
        revoked = true
        lock.unlock()
    }

    var isRevoked: Bool { lock.lock(); defer { lock.unlock() }; return revoked }

    /// The host made a request for this attempt, under this device key.
    func made(_ device: String) {
        lock.lock()
        request = device
        lock.unlock()
    }

    /// The device key of the request this attempt made, if it made one.
    var device: String? { lock.lock(); defer { lock.unlock() }; return request }
}

extension ChatFront {
    /// "Remove this computer", for its assistant on this link: the same
    /// forget as above and, with `erase`, its chat in the same request. When
    /// that pairing is over already, only its chat is left to delete. One
    /// that was made since is left alone, with its chat. True: nothing is
    /// left to ask for. False: not done, or not known.
    @MainActor
    func remove(assistant: String, device: String, erase: Bool) async -> Bool {
        var readable: Bool { !ended && hasReported && !snapshot.indeterminate }
        guard readable else { return false }
        if pairing(with: assistant) == device {
            let result = await withCheckedContinuation { (reply: CheckedContinuation<PhoneHost.Forgetting, Never>) in
                forget(assistant: assistant, device: device, erase: erase) { reply.resume(returning: $0) }
            }
            if result == .ended { return true }
            guard readable, pairing(with: assistant) != device else { return false }
        }
        guard erase, pairing(with: assistant) == nil else { return true }
        let kept = await withCheckedContinuation { (reply: CheckedContinuation<Bool?, Never>) in
            onHost { host in reply.resume(returning: await host.keepsChat(of: assistant, from: device)) }
        }
        guard let unchanged = kept, readable else { return false }
        guard unchanged, pairing(with: assistant) == nil else { return true }
        return await withCheckedContinuation { (reply: CheckedContinuation<Bool, Never>) in
            delete(assistant: assistant) { reply.resume(returning: $0) }
        }
    }

    @MainActor
    func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access) async -> Bool {
        let ticket = PairingTicket()
        let admitted = await withTaskCancellationHandler {
            while await answered(access, before: intent) {
                let result = await withCheckedContinuation { (reply: CheckedContinuation<PhoneHost.Admission, Never>) in
                    onHost { host in
                        reply.resume(returning: await host.assistantIntent(intent, using: access, ticket: ticket))
                    }
                }
                guard result == .asking else { return result == .admitted }
                // Asked again just now: its report is on the way here.
                await withCheckedContinuation { (reply: CheckedContinuation<Void, Never>) in hop { reply.resume() } }
            }
            return false
        } onCancel: { ticket.revoke() }
        // A refresh itself changes the reading. No callback may be applied
        // to a different phone or generation, even for the same assistant.
        return admitted && !ticket.isRevoked && !ended && scope == access.owner.scope
    }

    /// What was tapped on the screen waits while the computer is being asked
    /// again. False once its answer is another one than what the tap was
    /// made on, or none came in the usual time.
    @MainActor
    private func answered(_ access: AssistantDesk.Access, before intent: AssistantDesk.Intent) async -> Bool {
        while !Task.isCancelled, let report = remote?.operations, report.stands(on: access) {
            guard report.unanswered(for: intent) else { return true }
            await nextUpdate()
        }
        return false
    }

    @MainActor
    private func nextUpdate() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (reply: CheckedContinuation<Void, Never>) in
                if ended || Task.isCancelled { reply.resume() } else { updates[id] = reply }
            }
        } onCancel: {
            DispatchQueue.main.async { [weak self] in self?.updates.removeValue(forKey: id)?.resume() }
        }
    }

    @MainActor
    func enrollAssistant(_ target: AssistantIdentity, using access: AssistantDesk.Access,
                         into extra: ChatFront, intent: EnrollmentIntent) async -> Bool {
        guard !Task.isCancelled, !intent.cancelled, remote?.operations.access == access, !extra.ended else { return false }
        // A newly reserved host may still be starting. Drain earlier work
        // without blocking either serial queue while replies are in flight.
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            extra.onHost { _ in ready.resume() }
        }
        guard !Task.isCancelled, !intent.cancelled, remote?.operations.access == access, !extra.ended else { return false }
        let handed = await host.enrollAssistant(target, using: access, into: extra.host, intent: intent)
        return handed && !Task.isCancelled && !intent.cancelled && remote?.operations.access == access && !extra.ended
    }

    /// An existing front and a live check of the router's original selection.
    /// The router must cancel the intent on any loss of ownership or consent,
    /// including a switch away and back while the hosts are running.
    @MainActor
    struct FirstKeyDestination {
        let front: ChatFront
        let isCurrent: @MainActor () -> Bool
    }

    @MainActor
    private final class FirstKeySelection {
        var destination: FirstKeyDestination?
    }

    @MainActor
    private func permitsFirstKey(_ access: AssistantDesk.Access, intent: EnrollmentIntent) -> Bool {
        !Task.isCancelled && !intent.cancelled && !ended && scope == access.owner.scope &&
            remote?.operations.access == access && snapshot.reconciled && !snapshot.mustErase &&
            snapshot.unsettledDeletions.isEmpty && deleting.isEmpty
    }

    @MainActor
    func enrollFirstKey(_ target: AssistantIdentity, using access: AssistantDesk.Access, intent: EnrollmentIntent,
                        resolve: @MainActor @Sendable (AssistantOperationResult) async -> FirstKeyDestination?) async -> Bool {
        guard permitsFirstKey(access, intent: intent) else { return false }
        let selection = FirstKeySelection()
        let device = await host.enrollFirstKey(target, using: access, intent: intent) { [self] result in
            guard permitsFirstKey(access, intent: intent), let route = await resolve(result),
                  permitsFirstKey(access, intent: intent),
                  await host.permitsFirstKeyDrain(result, intent: intent) else { return nil }
            // Catalog inspection and the host proof can both suspend. Check
            // the front again before consulting the route or joining its queue.
            @MainActor func current() -> Bool {
                guard self.permitsFirstKey(access, intent: intent), route.front !== self,
                      route.isCurrent(), self.permitsFirstKey(access, intent: intent) else { return false }
                return !route.front.ended && route.front.deleting.isEmpty
            }
            guard current() else { return nil }
            let extra = route.front
            guard await intent.waitForDrain(of: extra), current() else { return nil }
            selection.destination = route
            return extra.host
        }
        guard let device, let destination = selection.destination else { return false }
        guard destination.isCurrent(), !destination.front.ended, permitsFirstKey(access, intent: intent) else {
            intent.cancel()
            await destination.front.host.giveUp(device: device)
            return false
        }
        return true
    }
}
