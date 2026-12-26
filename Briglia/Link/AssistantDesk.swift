import BrigliaLink
import Foundation

/// One journal per authenticated phone pairing and wipe generation. Only a
/// public operation can be written here, and the names the computer last
/// sent. In particular there is no control, offer, secret or enrollment
/// request in this format.
struct AssistantJournal: Equatable, Sendable, CustomDebugStringConvertible, CustomReflectable {
    struct Owner: Equatable, Sendable {
        let scope: ChatScope
        let pairing: Int64
    }

    let owner: Owner
    var revision: Int64 = 0
    var roster: String?
    /// The last list, without what each assistant was doing. For display
    /// while the computer can't be asked: it never permits anything.
    var known: ComputerDirectory?
    var computer: LinkPublicKey?
    var identity: AssistantIdentity?
    var pending: AssistantOperation?
    var deferred: AssistantOperation?
    /// The computer answered that it can't say what became of this one. It
    /// holds nothing up any more and is never sent again. Only its own
    /// result, however late, still counts, until another change is sent.
    var unsure: AssistantOperation?
    var attempts: [String] = []
    var receipt: AssistantOperationResult?
    var debugDescription: String { "AssistantJournal" }
    var customMirror: Mirror { Mirror(self, children: [:]) }

    init(owner: Owner) { self.owner = owner }

    // Only the canonical inner records cross the persistence boundary.
    private struct Record: Codable {
        let revision: Int64
        let roster: String?
        let known: String?
        let computer: String?
        let identity: String?
        let pending: String?
        let deferred: String?
        let unsure: String?
        let attempts: [String]
        let receipt: String?
    }

    func encoded() throws -> String {
        guard pending?.action.kind != .enroll, unsure?.action.kind != .enroll, receipt?.kind != .enroll,
              deferred == nil || deferred?.action.kind == .pick else { throw Failure.invalid }
        let value = Record(revision: revision, roster: roster, known: known?.json.encoded(),
                           computer: computer?.hex, identity: identity?.json.encoded(),
                           pending: pending?.json.encoded(), deferred: deferred?.json.encoded(),
                           unsure: unsure?.json.encoded(), attempts: attempts, receipt: receipt?.json.encoded())
        return String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    enum Failure: Error { case invalid }

    init(owner: Owner, encoded: String) throws {
        self.owner = owner
        let record = try JSONDecoder().decode(Record.self, from: Data(encoded.utf8))
        revision = record.revision
        roster = record.roster
        computer = try record.computer.map { try LinkPublicKey(hex: $0) }
        identity = try record.identity.map { try AssistantIdentity(json: LinkJSON.parse($0, maximumBytes: 4096)) }
        pending = try record.pending.map { try AssistantOperation(json: LinkJSON.parse($0, maximumBytes: 65_535)) }
        deferred = try record.deferred.map { try AssistantOperation(json: LinkJSON.parse($0, maximumBytes: 65_535)) }
        unsure = try record.unsure.map { try AssistantOperation(json: LinkJSON.parse($0, maximumBytes: 65_535)) }
        receipt = try record.receipt.map { try AssistantOperationResult(json: LinkJSON.parse($0, maximumBytes: 65_535)) }
        attempts = record.attempts
        let sent = pending ?? unsure
        let assistant = try LinkPublicKey(hex: owner.scope.assistant)
        guard revision >= 0, (identity == nil) == (computer == nil),
              identity == nil || identity?.key == assistant,
              sent?.action.kind != .enroll, receipt?.kind != .enroll, pending == nil || unsure == nil,
              deferred == nil || (deferred?.action.kind == .pick && deferred?.target == identity && deferred?.computer == computer),
              sent?.routes(to: assistant) != false, sent == nil || receipt == nil,
              attempts.isEmpty == (sent == nil),
              attempts.allSatisfy({ $0.hasPrefix("ao.") && UUID(uuidString: String($0.dropFirst(3))) != nil }) else {
            throw Failure.invalid
        }
        // Names that can't be read are only names: the next list brings them.
        if let text = record.known, let list = try? ComputerDirectory(json: LinkJSON.parse(text, maximumBytes: 65_535)),
           list.computer == computer, list.entries.first?.identity == identity {
            known = list
        }
    }

    /// The durable high water mark can reject stale data. It cannot confer
    /// authority. Equal revisions may refresh activity and what the user
    /// calls the computer, never membership.
    mutating func observe(_ directory: ComputerDirectory) throws {
        let rows = directory.entries.map {
            LinkJSON.array([$0.identity.json, .string($0.name), .string($0.character.rawValue)])
        }
        let digest = StableID.make(LinkJSON.array(rows).encoded())
        guard directory.revision >= revision,
              revision != directory.revision || roster == nil || roster == digest else { throw Failure.invalid }
        try bind(directory.computer, directory.entries[0].identity)
        revision = directory.revision
        roster = digest
        known = try ComputerDirectory(computer: directory.computer, revision: directory.revision, name: directory.name,
                                      reason: directory.reason, entries: directory.entries.map {
            try .init(identity: $0.identity, character: $0.character, name: $0.name, state: .unknown)
        })
    }

    mutating func bind(_ key: LinkPublicKey, _ target: AssistantIdentity) throws {
        guard target.key?.hex == owner.scope.assistant, computer == nil || computer == key,
              identity == nil || identity == target else { throw Failure.invalid }
        computer = key
        identity = target
    }

    mutating func advance(to committed: Int64?) {
        if let committed, committed > revision {
            revision = committed
            roster = nil
        }
    }
}

protocol AssistantOperationStore {
    /// Which assistant of which computer. In its own store: `device` is the
    /// phone's key in its pairing. In the store of its computer's first
    /// assistant: it was connected since that computer was scanned, and
    /// `device` is the phone's key in that scan. Throws, and changes
    /// nothing, for another assistant than the one bound before.
    func bindAssistant(_ identity: AssistantIdentity, computer: LinkPublicKey, device: LinkPublicKey) throws
    /// The assistants bound under this key of the phone.
    func boundAssistants(device: LinkPublicKey) throws -> Set<String>
    func assistantJournal(_ owner: AssistantJournal.Owner) throws -> AssistantJournal
    func saveAssistantJournal(_ value: AssistantJournal) throws
}

/// The authority for writes lives only here, in the desk of the receiving
/// host. Callers hold a revocable reference to a reading, never a document
/// that they can supply as evidence.
struct AssistantDesk: Sendable {
    struct Access: Sendable, Equatable {
        let owner: AssistantJournal.Owner
        fileprivate let reading = UUID()
        var assistant: String { owner.scope.assistant }
    }

    struct Report: Equatable, Sendable, CustomDebugStringConvertible, CustomReflectable {
        /// The pairing the next three were saved with, and its number.
        var owner: AssistantJournal.Owner?
        /// The computer this pairing belongs to, as it once said itself.
        /// Saved with the pairing: known also while the computer is off.
        var computer: LinkPublicKey?
        /// Which of its assistants the pairing is with, saved the same way.
        var identity: AssistantIdentity?
        /// Its last list, saved the same way. Only for names and pictures.
        var known: ComputerDirectory?
        var access: Access?
        var directory: ComputerDirectory?
        var picker: PickerSnapshot?
        var hosts: PickerHosts?
        /// The computer answered, but without them.
        var hostsMissing = false
        var refreshing = false
        /// Whether the computer has said since the last question which AI
        /// choices it has, or that it has none. Only for the screen.
        var choices = Choices.answered
        var lookingUp: PickerHostQuery?
        var pending: AssistantOperation?
        /// A pick acknowledged as deferred is never eligible for resend.
        var deferred: AssistantOperation?
        var retryable = false
        /// The computer can't say what became of it. Nothing waits for it.
        var unsure: AssistantOperation?
        var receipt: AssistantOperationResult?
        var enrolling: AssistantIdentity?
        var enrollmentResult: AssistantOperationResult?
        /// The computer sent its list after the last answer. A phone that
        /// was removed gets none.
        fileprivate(set) var listed = false
        /// Everything above says only what the computer answered since it was
        /// asked last: that is what may be acted on. This is what was on the
        /// screen when it was asked, for as long as its answer isn't there.
        var shown: Shown?
        /// The computer answered that this phone may not change it any more.
        /// One refused choice of an AI says nothing about the rest.
        var revoked: Bool {
            enrollmentResult?.code == .revoked || (receipt?.code == .revoked && receipt?.kind != .pick && !listed)
        }
        /// What is on the screen still waits for its answer.
        var unanswered: Bool { shown?.directory != nil || shown?.picker != nil }
        /// The same for what `intent` goes by. Everything but an AI somebody
        /// chose goes by the list alone.
        func unanswered(for intent: Intent) -> Bool {
            let operation: AssistantOperation?
            switch intent {
            case .refresh: return false
            case .hosts: operation = nil
            case .submit(let new): operation = new
            case .retry: operation = pending
            }
            switch operation?.action {
            case .edit, .delete, .create(_, _, nil): return shown?.directory != nil
            default: return unanswered
            }
        }
        /// For the screen: asking again changes nothing on it, only another
        /// answer does, or none in the usual time.
        var displayed: Report {
            guard let shown, access != nil else { return self }
            var value = self
            value.access = shown.access
            value.refreshing = refreshing && shown.loading
            value.directory = directory ?? shown.directory
            value.picker = picker ?? shown.picker
            guard unanswered else { return value }
            value.hosts = lookingUp == nil ? hosts ?? shown.hosts : nil
            value.lookingUp = lookingUp ?? shown.lookingUp
            value.retryable = shown.retryable && pending != nil
            return value
        }
        /// Does this reading, or what is on the screen, go by `access`?
        func stands(on access: Access) -> Bool { self.access == access || (self.access != nil && shown?.access == access) }
        /// A change refused on `access` was not sent: the desk notes one
        /// before it asks again, and takes none while it waits for an answer.
        func neverTook(_ operation: AssistantOperation, on access: Access) -> Bool {
            self.access?.owner == access.owner && pending == nil && newest != operation.operationID &&
                (unanswered || !stands(on: access))
        }
        /// The newest change this phone sent, whatever became of it.
        var newest: String? { (pending ?? unsure)?.operationID ?? receipt?.operationID }
        /// Nothing more is coming for a change that was sent when `before`
        /// was the newest: the computer can't say what became of it, or has
        /// taken another one since.
        func gaveUp(_ operation: AssistantOperation, after before: String?) -> Bool {
            unsure?.operationID == operation.operationID || (newest != before && newest != operation.operationID)
        }
        var debugDescription: String { "AssistantDesk.Report" }
        var customMirror: Mirror { Mirror(self, children: [:]) }
    }

    enum Choices: Sendable { case asked, late, answered }

    struct Shown: Equatable, Sendable {
        /// Open forms keep it while the answers say the same as before.
        var access: Access
        /// The first answers after connecting were not there yet either.
        var loading: Bool
        var directory: ComputerDirectory?
        var picker: PickerSnapshot?
        var hosts: PickerHosts?
        var lookingUp: PickerHostQuery?
        var retryable = false
    }

    enum Intent: Sendable {
        case refresh
        case hosts(PickerHostQuery)
        case submit(AssistantOperation)
        case retry(operationID: String)
    }

    enum Read: CaseIterable, Sendable { case directory, picker, hosts }
    private struct Inquiry: Sendable {
        /// Asked again while no answer comes. An answer to any of them counts.
        var messages: [ControlMessage] = []
        let at: Int64
        /// Nothing waits for this answer any more.
        var late: Bool
    }

    /// Seconds between questions for something that is missing: after 2, 4,
    /// 8, 16 and 30 s, then ever more rarely.
    static let pauses: [Int64] = [2, 2, 4, 8, 14, 30, 60, 120, 240, 300]

    private(set) var report = Report()
    private var waiting: [Read: Inquiry] = [:]
    private var wanted: Set<Read> = []
    private var last: [Read: Int64] = [:]
    /// How often each was asked for since it was last there.
    private var tries: [Read: Int] = [:]
    /// Since when what is on the screen waits for an answer, over all the
    /// questions that got none.
    private var silent: [Read: Int64] = [:]
    /// A change was answered since the last question: what stood on the
    /// reading before it is over.
    private var settled = false
    /// This computer drops every question of the desk without a word.
    private var unheard = false
    /// Its version knows neither the list nor the AI choices.
    private var hasNoList = false
    /// Its last answer had no AI choices. Nothing waits for the next one.
    private var noChoices = false
    private(set) var journal: AssistantJournal? {
        didSet {
            report.owner = journal?.owner
            report.computer = journal?.computer
            report.identity = journal?.identity
            report.known = journal?.known
        }
    }

    mutating func restore(_ value: AssistantJournal) {
        if journal?.owner != value.owner { self = AssistantDesk() }
        journal = value
        if report.receipt != value.receipt {
            settled = true
            report.listed = false
        }
        // What was on the screen before a choice that nobody can say
        // anything about doesn't stand in the way of the next one.
        if value.unsure?.action.kind == .pick, report.unsure != value.unsure { settled = true }
        report.pending = value.pending
        report.unsure = value.unsure
        report.deferred = value.deferred
        report.receipt = value.receipt
        report.retryable = false
    }

    mutating func close() {
        report.access = nil
        report.directory = nil
        report.picker = nil
        report.hosts = nil
        report.hostsMissing = false
        report.lookingUp = nil
        report.refreshing = false
        report.choices = .answered
        report.retryable = false
        report.enrolling = nil
        report.enrollmentResult = nil
        report.shown = nil
        waiting = [:]
        wanted = []
        silent = [:]
        tries = [:]
    }

    /// What the computer's state said last. Once it runs a newer version,
    /// it is asked.
    mutating func computer(ignoresQuestions: Bool, hasNoList: Bool) {
        self.hasNoList = hasNoList
        if hasNoList || ignoresQuestions { report.choices = .answered }
        // Its answer without AI choices came first, and was final.
        if hasNoList, report.shown?.picker != nil, waiting[.picker] == nil, !wanted.contains(.picker) { settle(.picker) }
        guard ignoresQuestions != unheard else { return }
        unheard = ignoresQuestions
        guard report.access != nil else { return }
        guard unheard else { return refresh() }
        wanted = []
        for read in Read.allCases { finished(read) }
    }

    mutating func refresh() {
        guard let owner = journal?.owner, !unheard || report.access?.owner != owner else { return }
        let before = report.displayed, since = silent
        close()
        let access = Access(owner: owner)
        report.access = access
        if let old = before.access, old.owner == owner {
            var shown = Shown(access: settled ? access : old, loading: before.refreshing)
            shown.directory = before.directory
            shown.picker = before.picker
            shown.retryable = before.retryable
            if !settled {
                shown.hosts = before.hosts
                shown.lookingUp = before.lookingUp
            }
            report.shown = shown
            silent = since
        }
        settled = false
        // A legacy pairing may be either role. Once bound to an extra
        // there is no reason to keep asking it for main's directory.
        wanted = unheard ? [] : journal?.identity?.isMain == false ? [.picker] : [.directory, .picker]
        report.choices = !asksAgain ? .answered : noChoices ? .late : .asked
        updateRefreshing()
    }

    mutating func lookup(_ query: PickerHostQuery) -> Bool {
        guard report.picker?.context == query.context,
              report.picker?.providers.contains(where: { $0.id == "openrouter" }) == true else { return false }
        if report.lookingUp == query { return true }
        report.hosts = nil
        report.hostsMissing = false
        report.lookingUp = query
        waiting[.hosts] = nil
        tries[.hosts] = nil
        wanted.insert(.hosts)
        return true
    }

    private mutating func finished(_ read: Read, busy: Bool = false) {
        waiting[read] = nil
        if read == .hosts { report.lookingUp = nil }
        updateRefreshing()
        // A computer that was busy for a moment said nothing about them.
        if !busy || !asksAgain { settle(read) }
    }

    private mutating func updateRefreshing() {
        report.refreshing = [Read.directory, .picker].contains {
            ($0 == .directory || !noChoices) && (wanted.contains($0) || waiting[$0]?.late == false)
        }
    }

    /// This assistant is one of a computer's list, so it has AI choices.
    private var asksAgain: Bool { journal?.identity != nil && !unheard && !hasNoList }

    /// The question or its answer was lost, or the AI choices were missing in
    /// the answer. (Whoever needs a missing list, or hosts, asks for them.)
    private func due(_ read: Read, now: Int64) -> Bool {
        guard let last = last[read], let tried = tries[read] else { return false }
        let pause = Self.pauses[min(tried, Self.pauses.count) - 1] * 1_000
        if waiting[read] != nil { return now - last >= max(pause, RemoteDesk.askSoonMilliseconds) }
        return read == .picker && report.picker == nil && asksAgain && now - last >= pause
    }

    /// The answer is there, or won't come any more: from now on the screen
    /// shows that. What stood on the reading before goes on only if it says
    /// the same, whatever the assistants are doing just now.
    private mutating func settle(_ read: Read) {
        guard read != .hosts, let shown = report.shown, let access = report.access else { return }
        silent[read] = nil
        let same: Bool
        if read == .directory {
            same = report.directory.map { shown.directory?.sameList(as: $0) == true } ?? (shown.directory == nil)
            report.shown?.directory = nil
        } else {
            same = report.picker?.json == shown.picker?.json
            report.shown?.picker = nil
            report.shown?.hosts = nil
            report.shown?.lookingUp = nil
            if same, shown.access != access, report.hosts == nil, report.lookingUp == nil {
                report.hosts = shown.hosts
                if let query = shown.lookingUp { _ = lookup(query) }
            }
        }
        if !same { report.shown?.access = access }
        if !report.refreshing, !report.unanswered, report.shown?.access == access { report.shown = nil }
    }

    /// One outstanding inquiry per kind. Coalesce invalidations and never
    /// poll a silent or legacy peer. Only an explicit refresh, a new session
    /// or an authenticated change starts another round. Within one, what is
    /// `due` is asked again.
    mutating func next(_ read: Read, now: Int64, id: @autoclosure () -> String) -> ControlMessage? {
        if let inquiry = waiting[read], now - inquiry.at >= RemoteDesk.inquiryMilliseconds { finished(read) }
        // Little needs the AI choices: the rest goes on without them.
        if read == .picker, let inquiry = waiting[read], now - inquiry.at >= RemoteDesk.askSoonMilliseconds {
            waiting[read]?.late = true
            if report.choices == .asked { report.choices = .late }
            updateRefreshing()
        }
        if read == .directory ? report.shown?.directory != nil : read == .picker && report.shown?.picker != nil {
            let since = silent[read] ?? now
            silent[read] = since
            if now - since >= RemoteDesk.inquiryMilliseconds { settle(read) }
        }
        guard report.access != nil, wanted.contains(read) || due(read, now: now),
              last[read].map({ now - $0 >= RemoteDesk.askSpacingMilliseconds }) ?? true else { return nil }
        let request: ControlMessage?
        switch read {
        case .directory: request = try? AssistantDiscovery.directoryRequest(id: id())
        case .picker: request = try? AssistantDiscovery.pickerRequest(id: id())
        case .hosts: request = try? report.lookingUp?.request(id: id())
        }
        guard let request else { return nil }
        var inquiry = waiting[read] ?? Inquiry(at: now, late: !wanted.contains(read))
        inquiry.messages.append(request)
        waiting[read] = inquiry
        wanted.remove(read)
        last[read] = now
        tries[read, default: 0] += 1
        return request
    }

    mutating func take(_ message: ControlMessage, from assistant: LinkPublicKey, now: Int64,
                       store: any AssistantOperationStore) -> Bool {
        guard var value = journal, report.access?.assistant == assistant.hex,
              let (read, inquiry) = waiting.first(where: { $0.value.messages.contains { $0.requestID == message.requestID } }),
              let question = inquiry.messages.first(where: { $0.requestID == message.requestID }) else { return false }
        var busy = false, open = false
        defer { if !open { finished(read, busy: busy) } }
        guard now - inquiry.at < RemoteDesk.inquiryMilliseconds else { return true }
        do {
            switch read {
            case .directory:
                guard let directory = try AssistantDiscovery.directory(in: message, for: question, main: assistant,
                                                                       minimumRevision: value.revision) else { return true }
                try value.observe(directory)
                if value != journal { try store.saveAssistantJournal(value) }
                journal = value
                report.directory = directory
                report.listed = true
            case .picker:
                report.choices = .answered
                guard let snapshot = try AssistantDiscovery.snapshot(in: message, for: question, assistant: assistant,
                                                                      computerKey: value.computer, target: value.identity) else {
                    busy = true
                    noChoices = true
                    if asksAgain { report.choices = .late }
                    return true
                }
                try value.bind(snapshot.context.computer, snapshot.context.target)
                if let operation = value.deferred, case .pick(let choice) = operation.action,
                   let change = snapshot.change, change.operationID == operation.operationID,
                   change.selection == choice.selection, change.status != .pending {
                    value.deferred = nil
                }
                if value != journal { try store.saveAssistantJournal(value) }
                journal = value
                report.deferred = value.deferred
                report.picker = snapshot
                tries[.picker] = nil
                noChoices = false
            case .hosts:
                guard let listing = try AssistantDiscovery.hosts(in: message, for: question, assistant: assistant),
                      listing.query.context == report.picker?.context else {
                    // The answer to another question may still bring them.
                    waiting[.hosts]?.messages.removeAll { $0.requestID == question.requestID }
                    open = waiting[.hosts]?.messages.isEmpty == false
                    report.hostsMissing = !open
                    return true
                }
                report.hosts = listing
                if listing.failure == .stale { report.picker = nil }
            }
        } catch {
            // Omitted, malformed, unbound or unreadable means unavailable.
        }
        return true
    }

    func permits(_ operation: AssistantOperation) -> Bool {
        guard let access = report.access, let assistant = try? LinkPublicKey(hex: access.assistant),
              operation.routes(to: assistant) else { return false }
        if operation.action.kind != .pick {
            guard let directory = report.directory, operation.matches(directory) else { return false }
        }
        switch operation.action {
        case .pick, .create(_, _, .some):
            guard let picker = report.picker else { return false }
            if operation.action.kind == .pick, report.deferred != nil || picker.change?.status == .pending { return false }
            return operation.matches(picker) || operation.matches(picker, listing: report.hosts)
        default: return true
        }
    }

    /// A retry never takes replacement fields. The host resolves the
    /// original bytes before checking mutable preconditions, even if a
    /// deletion already removed its target or a pick changed its own basis.
    func canRecover(_ operation: AssistantOperation) -> Bool {
        guard report.access != nil else { return false }
        switch operation.action {
        case .pick:
            return report.picker?.context.computer == operation.computer && report.picker?.context.target == operation.target
        case .create(_, _, .some):
            return report.directory?.computer == operation.computer && report.picker?.context.target == operation.target
        case .enroll:
            return false
        default:
            return report.directory?.computer == operation.computer
        }
    }

    /// A rename or deletion without its numbered answer, although the
    /// computer's list is another one since. Nobody can ask for it again on
    /// a page: the assistant may be gone. The phone can, with the very same
    /// request: the computer answers with the result it stored for it, or
    /// refuses it for the old number of the list. It never does it now.
    var overtaken: AssistantOperation? {
        guard report.retryable, let pending = journal?.pending,
              pending.action.kind == .edit || pending.action.kind == .delete,
              let asked = pending.revision, let list = report.directory, list.revision > asked else { return nil }
        return pending
    }

    mutating func transportWaiting(_ held: Set<String>) {
        guard let journal, let operation = journal.pending else { report.retryable = false; return }
        report.retryable = canRecover(operation) && held.isDisjoint(with: journal.attempts)
    }

    mutating func enrollment(_ target: AssistantIdentity?, result: AssistantOperationResult? = nil) {
        report.enrolling = target
        report.enrollmentResult = result
    }

    /// Only after the host has redeemed both matching halves. Pin the
    /// expected digest for rediscovery, without publishing a synthetic
    /// directory or accepting any other change at the same revision.
    mutating func pinFirstKey(_ result: AssistantOperationResult, store: any AssistantOperationStore) throws {
        guard let directory = report.directory, let original = report.enrolling, original.key == nil,
              report.enrollmentResult == result, result.kind == .enroll, result.code == .applied,
              result.computer == directory.computer, result.revision == directory.revision,
              result.target.id == original.id, result.target.generation == original.generation,
              result.target.key != nil, let index = directory.entries.firstIndex(where: { $0.identity == original }),
              var value = journal, value.owner == report.access?.owner, value.pending == nil,
              value.revision == directory.revision, value.roster != nil,
              try store.assistantJournal(value.owner) == value else { throw AssistantJournal.Failure.invalid }
        try value.observe(directory)
        var rows = directory.entries
        let row = rows[index]
        rows[index] = try .init(identity: result.target, character: row.character, name: row.name, state: row.state)
        let pinned = try ComputerDirectory(computer: directory.computer, revision: directory.revision,
                                           name: directory.name, reason: directory.reason, entries: rows)
        var expected = AssistantJournal(owner: value.owner)
        try expected.observe(pinned)
        value.roster = expected.roster
        value.known = expected.known
        try store.saveAssistantJournal(value)
        journal = value
        // The screen keeps its list, with the new key, until the next one.
        if let access = report.access {
            var shown = report.shown ?? Shown(access: access, loading: false)
            shown.directory = pinned
            report.shown = shown
        }
        report.directory = nil
    }
}

extension ComputerDirectory {
    /// Nothing but what the assistants are doing just now differs. Names by
    /// their bytes, even for equivalent Unicode.
    func sameList(as other: ComputerDirectory) -> Bool {
        computer == other.computer && revision == other.revision && reason == other.reason &&
            name.utf8.elementsEqual(other.name.utf8) && entries.count == other.entries.count &&
            zip(entries, other.entries).allSatisfy {
                $0.identity == $1.identity && $0.character == $1.character && $0.name.utf8.elementsEqual($1.name.utf8)
            }
    }
}
