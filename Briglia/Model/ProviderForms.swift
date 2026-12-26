import BrigliaLink
import Foundation

// The provider pages' own state, pure (the app's fourth slice, correction
// round 1, Codex's R3, R4 and R7): what a page shows and sends is decided
// here, where a test can reach it, and the SwiftUI pages only hold it.

/// A server page's form: what was loaded, typed and asked from it.
///
/// - **R3** an edit carries the identity, address and revision of the server
///   **as the form loaded it** (`basis`), kept until the page is opened again;
///   a later document never moves it. If that server is gone from the
///   computer's list, the form is not a new server: it cannot be saved.
/// - **R7** a check's answer belongs to the request this form asked
///   (`checkTag`) and to the address it asked about: once the address changes,
///   or for another page, it is not shown as this form's.
struct ServerForm: Equatable {
    /// Editing: the server's id and the basis it was loaded with.
    private(set) var editID: String?
    private(set) var basis: ProviderAsk.ServerBasis?
    var name = ""
    var address = ""
    var model = ""
    var responses = false
    /// The check this form asked, and the address it was for.
    private(set) var checkTag: UUID?
    private(set) var checkedAddress: String?
    /// The save this form asked.
    private(set) var saveTag: UUID?
    /// The chat changed under the page: nothing more is asked from it.
    private(set) var invalidated = false

    init() {}

    /// A form for editing `server`, as it is now.
    init(editing server: RemoteState.Server) {
        editID = server.id
        basis = ProviderAsk.ServerBasis(address: server.address, revision: server.revision)
        name = server.name
        address = server.address
        model = server.model
        responses = server.responses
    }

    /// (Round 2, R3) the form a page opens with: the edit of `requested`
    /// as it is in the list, or, when it is not there (removed meanwhile)
    /// or the list could not be read (`servers` nil), that same edit,
    /// unavailable: never a blank new-server form. A new server only when
    /// no edit was asked for.
    static func forPage(requested: String?, servers: [RemoteState.Server]?) -> ServerForm {
        guard let requested else { return ServerForm() }
        if let server = servers?.first(where: { $0.id == requested }) { return ServerForm(editing: server) }
        var form = ServerForm()
        form.editID = requested
        return form
    }

    var isEdit: Bool { editID != nil }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespaces) }

    /// The server being edited is gone from the computer's list (or the
    /// list was not read): not saved as a new one.
    func vanished(in servers: [RemoteState.Server]) -> Bool {
        guard let editID else { return false }
        // (Round 2, R3) an edit opened without its basis (the server was
        // missing at first load) is never available.
        return basis == nil || !servers.contains { $0.id == editID }
    }

    /// "Find models" for the address typed now.
    func checkAsk() -> ProviderAsk? {
        guard !invalidated, !ServerForm.trimmed(address).isEmpty else { return nil }
        return ProviderAsk(kind: .serverCheck(address: ServerForm.trimmed(address)))
    }

    mutating func checked(_ tag: UUID?) {
        checkTag = tag
        checkedAddress = tag == nil ? nil : ServerForm.trimmed(address)
    }

    /// The answer to this form's check, while the address is the one it was
    /// asked about.
    func checkResult(in presses: [RemoteView.Press]) -> RemoteView.Press? {
        guard let checkTag, checkedAddress == ServerForm.trimmed(address) else { return nil }
        return presses.first { $0.id == checkTag }
    }

    /// Save: an edit with the basis it was loaded with, or a new server.
    func saveAsk(servers: [RemoteState.Server]) -> ProviderAsk? {
        guard !invalidated, !vanished(in: servers) else { return nil }
        let name = ServerForm.trimmed(name), address = ServerForm.trimmed(address), model = ServerForm.trimmed(model)
        guard !name.isEmpty, !address.isEmpty, !model.isEmpty else { return nil }
        return ProviderAsk(kind: .serverSave(server: editID, basis: basis, name: name, address: address, model: model, responses: responses))
    }

    mutating func saved(_ tag: UUID?) { saveTag = tag }

    func saveResult(in presses: [RemoteView.Press]) -> RemoteView.Press? {
        guard let saveTag else { return nil }
        return presses.first { $0.id == saveTag }
    }

    /// The chat on the screen changed: everything typed is dropped and the
    /// page asks nothing more (an edit is never rebound to another chat).
    mutating func invalidate() {
        self = ServerForm()
        invalidated = true
    }
}

/// What the ChatGPT page shows of a sign-in (R4): the computer's document
/// first; the start's answer only until a reading taken after it, and never
/// once a later finish or cancel of that attempt was settled.
enum SignInPhase: Equatable {
    /// Nothing waits: a sign-in can be started.
    case idle
    case waiting(attempt: String, url: String?)
    /// The computer is finishing or cancelling it: nothing to press.
    case busy(attempt: String, state: String)

    var attempt: String? {
        switch self {
        case .idle: return nil
        case .waiting(let attempt, _), .busy(let attempt, _): return attempt
        }
    }

    /// (Round 2, R4) what the computer answered to a finish or a cancel of
    /// an attempt, read as it means it (`TelegramConcierge/CLI/Menu/
    /// PhoneSignIn.swift` at `2ad57185`, the same at `7e88de52`): these
    /// leave the attempt waiting; every other settled answer ends it.
    /// `bad_request` (line 296) and `revoked` (299) come before anything is
    /// done; `bad_address` (306) is the flow's refusal of the pasted address,
    /// after which "the sign-in still waits". A finish's other answers (its
    /// final state's code, 309 to 313, and `stale`, 300: the attempt is not
    /// the one waiting) and a cancel's (`cancelled`/`saved`, 336; `stale`,
    /// 331) end it.
    // Installation pauses admission before either operation runs.
    static let keepsTheAttempt: Set<String> = ["bad_request", "revoked", "bad_address", "busy"]

    /// The attempt a settled finish or cancel ended, and when it settled.
    private static func ended(_ press: RemoteView.Press) -> (attempt: String, at: Date)? {
        guard case .provider(let ask) = press.ask, case .signIn(let action, let attempt?, _) = ask.kind,
              action == "finish" || action == "cancel" else { return nil }
        let code: String
        switch press.outcome {
        case .done(let done, _): code = done
        case .refused(let refused, _, _): code = refused
        default: return nil
        }
        guard !keepsTheAttempt.contains(code) else { return nil }
        return (attempt, press.settledAt ?? press.at)
    }

    static func of(_ view: RemoteView?) -> SignInPhase {
        guard let view else { return .idle }
        let signIns = view.presses.filter { if case .provider(let ask) = $0.ask, case .signIn = ask.kind { return true } else { return false } }
        let endings = signIns.compactMap(ended)
        // When the document was asked for (not when it arrived: a reading
        // asked earlier can arrive later).
        let readAt = view.stateAskedAt ?? view.asOf
        // An attempt the computer ended in an answer that settled after the
        // document was asked for: the document's word about it is older.
        func endedAfterReading(_ attempt: String) -> Bool {
            endings.contains { ending in ending.attempt == attempt && (readAt.map { $0 <= ending.at } ?? true) }
        }
        if let signIn = view.signIn, !endedAfterReading(signIn.attempt) {
            switch signIn.state {
            case "waiting": return .waiting(attempt: signIn.attempt, url: signIn.url)
            case "finishing", "cancelling": return .busy(attempt: signIn.attempt, state: signIn.state)
            default: return .idle
            }
        }
        // No (current) word from the document. The start's answer stands only
        // if the document was asked for before the start was, and its
        // attempt was not ended since.
        guard let start = signIns.last(where: { if case .provider(let ask) = $0.ask, case .signIn("start", _, _) = ask.kind { return true } else { return false } }),
              case .done = start.outcome, let started = start.reply?.signIn else { return .idle }
        if let readAt, readAt >= start.at, view.signIn == nil { return .idle }
        if endings.contains(where: { $0.attempt == started.attempt }) { return .idle }
        return .waiting(attempt: started.attempt, url: started.url)
    }

    /// What the page says came of the newest press. A start that worked has
    /// signed nobody in yet, and it may still expire: no tick for it, none
    /// for a cancelled sign-in, and none of an earlier one while one waits.
    static func note(_ view: RemoteView?) -> RemoteView.Press? {
        guard let press = view?.latest({ if case .provider(let ask) = $0, case .signIn = ask.kind { return true } else { return false } }) else { return nil }
        if case .done(let code, _) = press.outcome, case .provider(let ask) = press.ask, case .signIn(let action, _, _) = ask.kind,
           action == "start" || code == "cancelled" || of(view) != .idle { return nil }
        return press
    }
}
