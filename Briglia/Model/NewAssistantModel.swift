import BrigliaLink
import Foundation
import Observation

/// Keep one flow with the drawer, using the same router passed to AppStore.
/// Prepare at the tap, before any presentation delay. Only the newest sheet
/// owns gestures. Closing it leaves the desk's write-ahead journal alone.
@MainActor @Observable
final class NewAssistantFlow {
    let store: AppStore
    let link: any AssistantLink
    fileprivate var current: UUID?
    // Cover the interval between a tap and publication of report.pending.
    // The desk remains the only durable owner of the operation.
    fileprivate var reservations: [ChatScope: CreationRequest] = [:]

    init(store: AppStore, link: any AssistantLink) {
        self.store = store
        self.link = link
    }

    func prepare(_ creation: AssistantPanel.Creation) -> NewAssistantModel {
        let id = UUID()
        current = id
        return NewAssistantModel(creation, flow: self, id: id)
    }

    /// Also available when the last free slot was taken and the drawer
    /// can no longer offer a new creation. Invoke on an explicit reopen.
    func resumePending(on main: AssistantTarget) -> NewAssistantModel? {
        guard let report = reading(main), let directory = report.directory,
              directory.computer.hex == main.assistant, let owner = report.access?.owner,
              report.pending?.action.kind == .create || reservations[owner.scope]?.owner == owner
        else { return nil }
        let model = prepare(.init(main: main, revision: String(directory.revision)))
        return model.hasRequest ? model : nil
    }

    fileprivate func reading(_ target: AssistantTarget) -> AssistantDesk.Report? {
        guard let report = store.aiReport(for: target),
              link.assistantOperations(for: target.assistant)?.displayed == report else { return nil }
        return report
    }
}

/// The main that owns the write and the chat underneath the sheet may
/// belong to different computers. Neither session may be substituted, but
/// only main has to be connected.
private struct CreationOrigin {
    let main: AssistantTarget
    let selected: ChatOrigin

    init?(_ main: AssistantTarget, in store: AppStore) {
        self.main = main
        selected = ChatOrigin(store)
        guard visible(in: store) else { return nil }
    }

    func visible(in store: AppStore) -> Bool {
        selected.current(in: store) && !store.isRecording && store.captureChat(main.assistant) == main
    }
}

@MainActor @Observable
private final class CreationRequest {
    let operation: AssistantOperation
    let owner: AssistantJournal.Owner
    let origin: CreationOrigin?
    private let previous: [AssistantIdentity]
    var sending = false
    var refused = false
    var delivered = false
    /// The reading it was sent on for the first time.
    var asked: AssistantDesk.Access?
    /// The newest change until then.
    var before: String?

    init(_ operation: AssistantOperation, owner: AssistantJournal.Owner, origin: CreationOrigin?,
         directory: ComputerDirectory?) {
        self.operation = operation
        self.owner = owner
        self.origin = origin
        // A recovered operation may already be reflected in a later roster.
        previous = directory?.revision == operation.revision ? directory?.entries.map(\.identity) ?? [] : []
    }

    func matches(_ pending: AssistantOperation?) -> Bool {
        // Swift String equality alone permits canonically equivalent names
        // with different bytes. Retry must reserve the very same payload.
        guard let pending, pending == operation else { return false }
        return pending.json.encoded().utf8.elementsEqual(operation.json.encoded().utf8)
    }

    func receipt(in report: AssistantDesk.Report) -> AssistantOperationResult? {
        guard report.access?.owner == owner, report.pending == nil,
              let result = report.receipt, result.matches(operation) else { return nil }
        if result.code == .applied, !isNew(result.target) { return nil }
        return result
    }

    func isNew(_ identity: AssistantIdentity) -> Bool {
        !previous.contains {
            $0.id == identity.id || $0.generation == identity.generation ||
            (identity.key != nil && $0.key == identity.key)
        }
    }

    func unsent(in report: AssistantDesk.Report) -> Bool {
        guard refused, !sending, let asked else { return false }
        return report.neverTook(operation, on: asked)
    }

    func unresolved(in report: AssistantDesk.Report) -> Bool {
        guard !delivered, report.access?.owner == owner else { return false }
        if let result = receipt(in: report) { return result.code == .applied }
        return sending || (!refused || report.pending != nil) && !report.gaveUp(operation, after: before)
    }
}

private extension ComputerDirectory {
    /// Only activity can change under an open form. Keep the original
    /// ordering and compare display text by bytes, even for equivalent Unicode.
    func matchesCreationForm(_ original: ComputerDirectory) -> Bool {
        guard computer == original.computer, revision == original.revision,
              name.utf8.elementsEqual(original.name.utf8), reason == original.reason,
              entries.count == original.entries.count else { return false }
        return zip(entries, original.entries).allSatisfy { row, old in
            guard row.identity == old.identity, row.character == old.character,
                  row.name.utf8.elementsEqual(old.name.utf8) else { return false }
            switch (old.state, row.state) {
            case (.free, .working), (.working, .free): return true
            default: return old.state == row.state
            }
        }
    }
}

@MainActor @Observable
final class NewAssistantModel: Identifiable {
    enum State: Equatable {
        /// `loading`: the list is there, its AI settings are on their way.
        case loading, editing, empty, unsupported, updateHost, unavailable, busy, full, stale
        case waiting, unconfirmed, rejected(AssistantOperationResult.Code), created
    }

    struct Picker: Identifiable {
        let id = UUID()
        let context: AIChoiceContext
        let portrait: AssistantPanel.Portrait
        let name: String
    }

    struct Apply: Equatable {
        fileprivate let version: UUID
        let access: AssistantDesk.Access
        let operation: AssistantOperation
        let retry: Bool
    }

    let id: UUID
    let flow: NewAssistantFlow
    private(set) var source: AssistantPanel.Creation
    private let anchor: CreationOrigin?
    private var initial: AssistantDesk.Report?
    private(set) var context: AIChoiceContext?
    private let operationID = UUID().uuidString
    private var version = UUID()
    private var closed = false
    private var request: CreationRequest?
    /// The last tap was not sent: the computer's list is another one now.
    private(set) var outdated = false
    private(set) var picker: Picker?
    private(set) var choice: AICreationChoice?
    private(set) var character: AssistantCharacter?
    /// As typed in the field.
    private(set) var name = ""
    /// What is checked, shown for confirmation and sent.
    var finalName: String { AssistantSettingsModel.trimmed(name) }
    /// The character's own name: nobody typed one.
    var nameIsSuggested: Bool { finalName == character?.rawValue.capitalized }
    private(set) var free: [AssistantCharacter]

    fileprivate init(_ source: AssistantPanel.Creation, flow: NewAssistantFlow, id: UUID) {
        self.id = id
        self.flow = flow
        self.source = source
        let report = flow.reading(source.main)
        let directory = report?.directory
        initial = report
        anchor = CreationOrigin(source.main, in: flow.store)
        if let directory, let access = report?.access, String(directory.revision) == source.revision,
           directory.computer.hex == source.main.assistant {
            context = .creation(main: source.main, using: access, revision: directory.revision, in: flow.store)
            let used = Set(directory.entries.map(\.character))
            free = AssistantCharacter.allCases.filter { !used.contains($0) }
        } else {
            context = nil
            free = []
        }
        guard let report, let owner = report.access?.owner else { return }
        let scope = owner.scope
        if let held = flow.reservations[scope], held.unresolved(in: report) {
            request = held
        } else if let pending = report.pending, case .create = pending.action,
                  pending.computer.hex == source.main.assistant {
            // A restart loses the old navigation gesture, never the ID.
            request = CreationRequest(pending, owner: owner, origin: nil, directory: directory)
        }
        flow.reservations[scope] = request
        if let request, case let .create(savedName, savedCharacter, _) = request.operation.action {
            character = savedCharacter
            name = savedName
        } else if let first = free.first {
            character = first
            name = first.rawValue.capitalized
        }
    }

    var computerName: String? { initial?.directory?.name }
    var mainName: String? { initial?.directory?.entries.first?.name }
    var inheritedModel: String? { AIChoiceLabel(context?.active)?.model }
    var hasRequest: Bool { request != nil }
    private var active: Bool { !closed && flow.current == id }
    private var visible: Bool { active && anchor?.visible(in: flow.store) == true }

    private var reading: AssistantDesk.Report? {
        guard let report = flow.reading(source.main), report.access?.owner == initial?.access?.owner else { return nil }
        if let directory = report.directory {
            guard directory.computer.hex == source.main.assistant,
                  directory.entries.first?.identity == (request?.operation.target ?? initial?.directory?.entries.first?.identity)
            else { return nil }
        }
        if let basis = report.picker?.context {
            guard basis.computer.hex == source.main.assistant,
                  basis.target == (request?.operation.target ?? initial?.picker?.context.target ??
                                   initial?.directory?.entries.first?.identity) else { return nil }
        }
        return report
    }

    var state: State {
        if let request {
            guard let report = reading else { return .unconfirmed }
            if let receipt = request.receipt(in: report) {
                return receipt.code == .applied ? .created : .rejected(receipt.code)
            }
            if request.sending { return .waiting }
            guard request.matches(report.pending), !report.retryable, !request.refused else { return .unconfirmed }
            return .waiting
        }
        guard visible else { return .stale }
        guard let initial else { return .unsupported }
        guard let report = reading else { return .stale }
        guard report.access == initial.access else {
            return report.directory?.reason == .full ? .full : report.directory?.reason == .updateHost ? .updateHost : .stale
        }
        if report.refreshing { return .loading }
        guard let directory = report.directory else { return .unsupported }
        guard String(directory.revision) == source.revision, let original = initial.directory,
              directory.matchesCreationForm(original) else { return .stale }
        switch directory.reason {
        case .full: return .full
        case .updateHost: return .updateHost
        case .busy: return .busy
        case .unavailable: return .unavailable
        case nil: break
        }
        guard reachable, directory.entries.first?.state != .off else { return .unavailable }
        guard report.pending == nil, report.enrolling == nil, report.deferred == nil,
              report.picker?.change?.status != .pending else { return .busy }
        guard initial.picker != nil else { return .loading }
        // LinkJSON compares exact bytes, including the picker and host labels
        // that Swift String equality would treat as canonically equivalent.
        guard let context, context.current(in: flow.store) == report, !free.isEmpty,
              report.picker?.json == context.snapshot.json else { return .stale }
        return context.snapshot.providers.isEmpty ? .empty : .editing
    }

    /// The computer is out of reach or busy, or its answer is on its way. The
    /// form can be filled in and stays as it is; only Create needs an answer.
    var paused: Bool {
        guard request == nil, visible, context?.snapshot.providers.isEmpty != true, !free.isEmpty else { return false }
        return [.loading, .stale, .busy, .unavailable, .unsupported].contains(state)
    }

    /// The computer is answering just now.
    var loading: Bool { flow.reading(source.main)?.refreshing == true }

    /// Takes the newest list and AI settings of the same computer into the
    /// open form. A button drawn before cannot be used any more. A form that
    /// was opened before the AI settings were there gets them here.
    func refresh() {
        recall()
        guard request == nil, visible, let before = initial?.directory, let latest = reading,
              !latest.refreshing, let access = latest.access, let directory = latest.directory,
              context?.current(in: flow.store) == nil || !directory.matchesCreationForm(before),
              let fresh = AIChoiceContext.creation(main: source.main, using: access, revision: directory.revision,
                                                   in: flow.store) else { return }
        initial = latest
        self.context = fresh
        source = .init(main: source.main, revision: String(directory.revision))
        version = UUID()
        choice = choice?.renewed(on: fresh) ?? choice
        let used = Set(directory.entries.map(\.character))
        free = AssistantCharacter.allCases.filter { !used.contains($0) }
        if let taken = character, !free.contains(taken) {
            let suggested = nameIsSuggested
            character = free.first
            if let next = free.first, suggested { name = next.rawValue.capitalized }
        }
    }

    /// Nothing was sent, so the form can be used again.
    private func recall() {
        guard let request, let report = reading, request.unsent(in: report) else { return }
        if flow.reservations[request.owner.scope] === request { flow.reservations[request.owner.scope] = nil }
        self.request = nil
        version = UUID()
        outdated = report.directory != nil && report.access != initial?.access
    }

    private var reachable: Bool {
        guard let row = flow.store.assistants.first(where: { $0.chatTarget == source.main }) else { return false }
        return !row.state.isOffline && !row.state.isDisconnected && row.state != .connecting
    }

    func close() {
        closed = true
        picker = nil
    }

    func select(_ value: AssistantCharacter) {
        guard state == .editing || paused, picker == nil, free.contains(value) else { return }
        // A name the user typed stays; the previous picture's own name goes with it.
        let typed = !finalName.isEmpty && !nameIsSuggested
        character = value
        if !typed { name = value.rawValue.capitalized }
        outdated = false
        version = UUID()
    }

    /// A text field writes its text once more when the keyboard closes. That
    /// is no change: the button whose tap closed it still counts.
    func rename(_ value: String) {
        guard state == .editing || paused, picker == nil, !value.utf8.elementsEqual(name.utf8) else { return }
        name = value
        outdated = false
        version = UUID()
    }

    func inherit() {
        guard state == .editing || paused, picker == nil, inheritedModel != nil else { return }
        choice = nil
        version = UUID()
    }

    func chooseAI() {
        guard state == .editing, picker == nil, let context, let character,
              let portrait = AssistantPanel.Portrait(rawValue: character.rawValue) else { return }
        version = UUID()
        picker = Picker(context: context, portrait: portrait, name: finalName)
    }

    func cancelPicker(_ page: Picker) {
        if page.id == picker?.id { picker = nil }
    }

    func accept(_ result: AICreationChoice, from page: Picker) {
        guard picker?.id == page.id, state == .editing, result.context == context,
              result.valid(in: flow.store) else { return }
        picker = nil
        choice = result
        version = UUID()
    }

    /// The presenting owner routes settings to context.source and should
    /// recheck context.current(in:) if navigation is delayed.
    func accounts(from page: Picker? = nil) -> AIChoiceContext? {
        guard page?.id == picker?.id, let context,
              page == nil ? state == .empty : state == .editing else { return nil }
        close()
        return context
    }

    private var proposed: AssistantOperation? {
        guard let directory = initial?.directory, let main = directory.entries.first?.identity, let character,
              free.contains(character), let operation = try? AssistantOperation(
                operationID: operationID, computer: directory.computer, target: main,
                revision: directory.revision, action: .create(name: finalName, character: character, choice: choice?.choice)
              ), operation.matches(directory) else { return nil }
        return operation
    }

    var nameAvailable: Bool { proposed != nil }
    var nameProblem: String? {
        nameAvailable ? nil : AssistantSettingsModel.problem(finalName, taken: initial?.directory?.entries ?? [])
    }

    var button: Apply? {
        guard visible, picker == nil, let report = reading, let access = report.access,
              reachable, report.enrolling == nil else { return nil }
        if let request {
            guard !request.sending, !request.delivered, report.retryable, request.matches(report.pending),
                  report.receipt == nil, report.directory?.entries.first?.identity == request.operation.target
            else { return nil }
            if case .create(_, _, .some) = request.operation.action, report.picker == nil { return nil }
            return Apply(version: version, access: access, operation: request.operation, retry: true)
        }
        guard state == .editing, let operation = proposed, let context,
              report.receipt?.operationID != operation.operationID else { return nil }
        if let choice {
            guard choice.context == context, choice.valid(in: flow.store),
                  operation.matches(context.snapshot, listing: choice.listing) else { return nil }
            if let listing = choice.listing, report.hosts?.json != listing.json { return nil }
        } else if inheritedModel == nil { return nil }
        return Apply(version: version, access: access, operation: operation, retry: false)
    }

    /// Reserve the exact displayed write before yielding the main actor.
    /// Admission (including a negative answer) does not settle a journal.
    func apply(_ displayed: Apply) async {
        guard !Task.isCancelled, button == displayed else { return }
        version = UUID()
        let held: CreationRequest
        let intent: AssistantDesk.Intent
        if let request {
            held = request
            held.asked = nil
            intent = .retry(operationID: request.operation.operationID)
        } else {
            held = CreationRequest(displayed.operation, owner: displayed.access.owner, origin: anchor,
                                   directory: initial?.directory)
            held.asked = displayed.access
            held.before = reading?.newest
            request = held
            flow.reservations[held.owner.scope] = held
            intent = .submit(held.operation)
        }
        held.sending = true
        outdated = false
        let admitted = await flow.link.assistantIntent(intent, using: displayed.access)
        held.refused = !admitted
        held.sending = false
        refresh()
    }

    func takeCompletion() -> CreatedAssistant? {
        guard active, let request, !request.delivered, let report = reading,
              let result = request.receipt(in: report), result.code == .applied,
              let revision = result.revision else { return nil }
        request.delivered = true
        flow.reservations[request.owner.scope] = nil
        return CreatedAssistant(result, revision: revision, request: request, model: self)
    }
}

/// A successful creation is final even when its chat is not ready yet.
/// The presenter retains this value after closing the sheet and calls
/// advance on store revisions until opened or stale. With automatic
/// enrollment enabled, leave enrollIfNeeded false to avoid racing it.
@MainActor
final class CreatedAssistant {
    enum Progress: Equatable { case waiting, opened, stale }

    let computer: LinkPublicKey
    let identity: AssistantIdentity
    let operationID: String
    let revision: Int64
    private let main: AssistantTarget
    private let request: CreationRequest
    private let flow: NewAssistantFlow
    private let presentation: UUID
    private var resolved: AssistantIdentity?
    private var attempted: AssistantDesk.Access?
    private var finished: Progress?

    fileprivate init(_ receipt: AssistantOperationResult, revision: Int64,
                     request: CreationRequest, model: NewAssistantModel) {
        computer = receipt.computer
        identity = receipt.target
        operationID = receipt.operationID
        self.revision = revision
        main = model.source.main
        self.request = request
        flow = model.flow
        presentation = model.id
        if identity.key != nil { resolved = identity }
    }

    private func finish(_ progress: Progress) -> Progress {
        finished = progress
        return progress
    }

    func advance(enrollIfNeeded: Bool = false) async -> Progress {
        if let finished { return finished }
        let store = flow.store
        guard !Task.isCancelled else { return .waiting }
        guard flow.current == presentation, let origin = request.origin, origin.main == main,
              origin.visible(in: store) else { return finish(.stale) }
        guard let report = flow.reading(main), let access = report.access else { return .waiting }
        guard access.owner == request.owner else { return finish(.stale) }
        if let basis = report.picker?.context,
           basis.computer != computer || basis.target != request.operation.target { return finish(.stale) }
        guard let directory = report.directory, directory.revision >= revision else { return .waiting }
        guard directory.computer == computer, directory.entries.first?.identity == request.operation.target,
              let member = directory.entries.first(where: { $0.identity.id == identity.id }),
              member.identity.generation == identity.generation else { return finish(.stale) }
        guard let key = member.identity.key else { return .waiting }
        guard request.isNew(member.identity), resolved == nil || resolved == member.identity else { return finish(.stale) }
        resolved = member.identity

        // Its chat opens as soon as it is connected. Its AI choices can come later.
        if let row = store.assistants.first(where: { $0.id == key.hex }), !row.state.isDisconnected {
            guard !row.state.isOffline, row.state != .connecting,
                  let target = row.chatTarget, let extra = flow.reading(target) else { return .waiting }
            if let basis = extra.picker?.context,
               basis.computer != computer || basis.target != member.identity { return finish(.stale) }
            guard extra.directory == nil, store.captureChat(key.hex) == target else { return finish(.stale) }
            return finish(store.selectChat(target, ifUnchanged: origin.selected.selection) ? .opened : .stale)
        }

        // A grant needs the newest answer, not what is on the screen.
        guard enrollIfNeeded, let access = flow.link.assistantOperations(for: main.assistant)?.access,
              attempted != access, report.pending == nil, report.enrolling == nil else {
            return .waiting
        }
        attempted = access
        _ = await flow.link.enrollAssistant(member.identity, using: access)
        // A grant only starts pairing. Resolve everything again after the
        // await, including the user's original navigation intent.
        return await advance()
    }
}
