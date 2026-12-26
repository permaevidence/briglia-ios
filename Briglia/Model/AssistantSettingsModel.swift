import BrigliaLink
import Foundation
import Observation

@MainActor
protocol AssistantOwnerCheck: AnyObject {
    /// Without a passcode iOS can't check who is holding the iPhone.
    var hasPasscode: Bool { get }
    /// iOS asks in its own words. `name`: whom this deletes.
    func evaluate(deleting name: String, _ completion: @escaping @MainActor @Sendable (Bool) -> Void)
    func cancel()
}

extension AssistantOwnerCheck {
    var hasPasscode: Bool { true }
}

@MainActor @Observable
final class AssistantSettingsModel: Identifiable {
    enum State: Equatable {
        case editing, review, authenticating, denied, noPasscode, confirmed
        case busy, stale, waiting, unconfirmed, readOnly
        case rejected(AssistantOperationResult.Code), applied
        /// Not confirmed as such. The computer's newest list shows it.
        case found, unchanged
    }

    struct Button: Equatable {
        fileprivate let version: UUID
        let operation: AssistantOperation
        let retry: Bool
    }

    struct Completion {
        let scope: AssistantSettingsScope
        let operation: AssistantOperation
        let result: AssistantOperationResult
    }

    let id = UUID()
    private(set) var scope: AssistantSettingsScope
    private(set) var free: [AssistantCharacter]
    /// As typed in the field.
    private(set) var name: String
    private(set) var character: AssistantCharacter
    private let flow: AssistantSettingsFlow
    private let operationID = UUID().uuidString
    private var request: AssistantSettingsRequest?
    private var version = UUID()
    private var closed = false
    /// The change was made and the page goes away.
    private(set) var delivered = false
    private var retried = false
    /// The last tap was not sent: the computer's list is another one now.
    private(set) var outdated = false
    private var active = true
    private var review: State?
    private var check: (any AssistantOwnerCheck)?
    private var dispatch: Task<Void, Never>?

    init(scope: AssistantSettingsScope, flow: AssistantSettingsFlow, request: AssistantSettingsRequest?) {
        self.scope = scope
        self.flow = flow
        self.request = request
        let used = Set(scope.directory.entries.map(\.character))
        free = AssistantCharacter.allCases.filter { !used.contains($0) }
        name = scope.entry.name
        character = scope.entry.character
        if let request, request.belongs(to: scope),
           case .edit(let savedName, let savedCharacter) = request.operation.action {
            name = savedName ?? scope.entry.name
            character = savedCharacter ?? scope.entry.character
        }
    }

    /// What is checked, shown for confirmation and sent.
    var finalName: String { Self.trimmed(name) }
    private var renamed: Bool { !finalName.utf8.elementsEqual(scope.entry.name.utf8) }
    var changed: Bool { renamed || character != scope.entry.character }
    var hasRequest: Bool { request != nil }
    var asksDeletion: Bool { request?.operation.action.kind == .delete }
    var isMain: Bool { scope.entry.identity.isMain || scope.entry.identity.key == scope.directory.computer }
    /// Its own character first, unless this version has no picture for it.
    var choices: [AssistantCharacter] {
        AssistantCharacter.allCases.filter { $0 == scope.entry.character } + free
    }
    var nameAvailable: Bool { !changed || edit != nil }
    var nameProblem: String? {
        nameAvailable ? nil : Self.problem(finalName, taken: scope.directory.entries.filter { $0.identity != scope.entry.identity })
    }

    /// Keyboards add a space after a suggested word.
    static func trimmed(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// What to change in a trimmed name that can't be used. Nil: it isn't the name.
    static func problem(_ name: String, taken entries: [ComputerDirectory.Entry]) -> String? {
        if name.isEmpty { return L("Enter a name.") }
        if name.count > 40 { return L("Use at most 40 characters.") }
        if name.utf8.count > 1024 || name.rangeOfCharacter(from: .newlines.union(.controlCharacters)) != nil {
            return L("The name must be on one line, without special characters.")
        }
        if name.lowercased() == "confirm" { return L("“confirm” is reserved. Choose another name.") }
        return entries.contains { $0.name.lowercased() == name.lowercased() }
            ? L("This name is already in use. Choose another one.") : nil
    }

    /// That it didn't start, and what helps, as the list says it now.
    var notStarted: String? {
        let row = store.assistantPanel.sections.flatMap(\.rows).first { $0.member == scope.member }
        guard row?.state == .failed, let halted = row?.state.halted(scope.entry.name) else { return nil }
        return halted.title + ". " + halted.detail
    }

    /// Why the fields can't be sent just now.
    var obstacle: AssistantObstacle? { paused ? AssistantObstacle(editing: scope.member, in: store) : nil }
    private var store: AppStore { flow.store }
    /// Only the fields: nothing was sent and no deletion is being confirmed.
    var drafting: Bool { !closed && request == nil && review == nil }
    /// The page stays without a connection too: for what was typed, or to say
    /// that a confirmation no longer counts or that the answer is missing.
    var stays: Bool {
        !closed && (drafting || (review != nil && ticket(deletion) == nil) || state == .unconfirmed)
    }
    /// The fields stay while the computer is out of reach or busy.
    var paused: Bool { drafting && (state == .stale || state == .busy) }

    private func proposal(_ action: AssistantOperation.Action) -> AssistantOperation? {
        guard let operation = try? AssistantOperation(operationID: operationID, computer: scope.directory.computer,
                target: scope.entry.identity, revision: scope.directory.revision, action: action),
              operation.matches(scope.directory) else { return nil }
        return operation
    }

    private var edit: AssistantOperation? {
        if let request {
            return request.operation.action.kind == .edit ? request.operation : nil
        }
        return proposal(.edit(name: renamed ? finalName : nil,
                              character: character == scope.entry.character ? nil : character))
    }

    private var deletion: AssistantOperation? {
        guard !isMain, !changed else { return nil }
        if let request {
            return request.operation.action.kind == .delete ? request.operation : nil
        }
        return proposal(.delete(confirmedName: scope.entry.name))
    }

    private var result: AssistantOperationResult? {
        guard !closed, let request, !request.sending, request.belongs(to: scope) else { return nil }
        return scope.result(for: request.operation, in: store)
    }

    private func busy(_ report: AssistantDesk.Report) -> Bool {
        // Nothing here goes by the AI choices, which can come after the list.
        (report.refreshing && report.picker != nil) || report.enrolling != nil || report.deferred != nil ||
        report.picker?.change?.status == .pending || report.directory?.reason == .busy ||
        report.directory?.reason == .unavailable || store.scannerRouter?.isChanging(on: scope.main.assistant) != false
    }

    private func canRetry(_ request: AssistantSettingsRequest, in report: AssistantDesk.Report) -> Bool {
        !request.sending && !retried && report.retryable && report.receipt == nil &&
        request.belongs(to: scope) && request.matches(report.pending) && !busy(report)
    }

    var state: State {
        guard !closed else { return .stale }
        if let result, let request {
            // Only a deletion stops the assistant. For any other change the
            // computer means that it is just starting or ending: busy.
            if result.code == .stopFailed, !asksDeletion { return .rejected(.busy) }
            guard result.code == .stale else { return result.code == .applied ? .applied : .rejected(result.code) }
            switch scope.finding(on: request.operation, in: store) {
            case .waiting: return .waiting
            case .done: return .found
            case .unchanged: return .unchanged
            case .unknown: return .rejected(.stale)
            }
        }
        guard let report = scope.current(in: store) else { return hasRequest ? .unconfirmed : .stale }
        if let request {
            guard request.belongs(to: scope) else { return .readOnly }
            if request.sending { return .waiting }
            if canRetry(request, in: report) { return review ?? .unconfirmed }
            return request.matches(report.pending) && !report.retryable && !request.refused ? .waiting : .unconfirmed
        }
        if let pending = report.pending {
            return pending.action.kind == .delete || pending.action.kind == .edit ? .readOnly : .busy
        }
        guard !busy(report), report.receipt?.operationID != operationID else { return .busy }
        return review ?? .editing
    }

    /// Not for the same text, which the field writes once more when the
    /// keyboard closes: the button whose tap closed it still counts.
    func rename(_ value: String) {
        guard active, state == .editing || paused, !value.utf8.elementsEqual(name.utf8) else { return }
        version = UUID()
        outdated = false
        name = value
    }

    func select(_ value: AssistantCharacter) {
        guard active, state == .editing || paused, choices.contains(value) else { return }
        version = UUID()
        outdated = false
        character = value
    }

    // Every step, including the final named button, independently checks
    // the same wire payload, reading and reservation. A retry has no fields.
    private func ticket(_ operation: AssistantOperation?) -> Button? {
        guard !closed, let operation, let report = scope.current(in: store), !busy(report),
              operation.action.kind != .delete || !isMain else { return nil }
        if let request {
            guard canRetry(request, in: report), request.matches(operation) else { return nil }
            return Button(version: version, operation: request.operation, retry: true)
        }
        guard report.pending == nil, report.receipt?.operationID != operation.operationID else { return nil }
        return Button(version: version, operation: operation, retry: false)
    }

    var reviewButton: Button? {
        guard active, review == nil else { return nil }
        return ticket(deletion)
    }

    func reviewDeletion(_ displayed: Button) {
        guard !isMain, reviewButton == displayed else { return }
        version = UUID()
        outdated = false
        review = .review
    }

    var verificationButton: Button? {
        guard active, review == .review || review == .denied || review == .noPasscode else { return nil }
        return ticket(deletion)
    }

    func authenticate(_ displayed: Button) {
        if check != nil {
            cancelReview()
            return
        }
        guard !isMain, verificationButton == displayed else { return }
        let attempt = UUID()
        version = attempt
        let fresh = flow.makeCheck()
        guard fresh.hasPasscode else {
            review = .noPasscode
            return
        }
        review = .authenticating
        check = fresh
        fresh.evaluate(deleting: scope.entry.name) { [weak self] success in
            self?.finishCheck(attempt, success: success)
        }
    }

    private func finishCheck(_ attempt: UUID, success: Bool) {
        guard version == attempt else { return }
        guard review == .authenticating, let current = check, ticket(deletion) != nil else {
            loseReview()
            return
        }
        check = nil
        review = success ? .confirmed : .denied
        current.cancel()
    }

    func cancelReview() {
        version = UUID()
        review = nil
        let previous = check
        check = nil
        previous?.cancel()
    }

    /// Not the person's doing: the page says that nothing was sent.
    private func loseReview() {
        outdated = outdated || review != nil
        cancelReview()
    }

    /// The system prompt can temporarily make the scene inactive, even
    /// while delivering its reply. Only an active scene can take a gesture.
    func activityChanged(active: Bool, background: Bool) {
        self.active = active && !background
        if background {
            cancelReview()
            dispatch?.cancel()
        }
        reconcile()
    }

    func reconcile() {
        if review != nil, ticket(deletion) == nil { loseReview() }
        recall()
        refresh()
        if dispatch != nil, scope.current(in: store) == nil {
            dispatch?.cancel()
        }
    }

    /// Nothing was sent, so the fields can be used again.
    private func recall() {
        guard let request, let report = store.aiReport(for: scope.main), request.unsent(in: report) else { return }
        flow.release(request)
        self.request = nil
        version = UUID()
        outdated = report.directory != nil && scope.current(in: store) == nil
    }

    /// The newest list under the same fields: what was changed here stays.
    /// A button drawn before cannot be used any more.
    private func refresh() {
        guard drafting, scope.current(in: store) == nil,
              let fresh = AssistantSettingsScope(scope.member, from: scope.origin, in: store), fresh.sameAssistant(as: scope) else { return }
        let used = Set(fresh.directory.entries.map(\.character))
        free = AssistantCharacter.allCases.filter { !used.contains($0) }
        // A space just typed stays, unless the name itself is another one now.
        if !renamed, !fresh.entry.name.utf8.elementsEqual(scope.entry.name.utf8) { name = fresh.entry.name }
        if character == scope.entry.character || !free.contains(character) { character = fresh.entry.character }
        scope = fresh
        version = UUID()
    }

    func close() {
        closed = true
        cancelReview()
        dispatch?.cancel()
    }

    var applyButton: Button? {
        guard active else { return nil }
        if review == .confirmed { return ticket(deletion) }
        guard review == nil else { return nil }
        return ticket(edit)
    }

    func apply(_ displayed: Button) async {
        guard dispatch == nil else { return }
        guard !Task.isCancelled, applyButton == displayed else {
            if displayed.version == version { loseReview() }
            return
        }
        // Dismissal or backgrounding can revoke this task while the router
        // waits for a slot. Recheck before reserving so cancellation before
        // dispatch cannot leave a phantom unconfirmed operation.
        let task = Task { @MainActor in await self.submit(displayed) }
        dispatch = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: { task.cancel() }
        dispatch = nil
        reconcile()
    }

    private func submit(_ displayed: Button) async {
        guard !Task.isCancelled, applyButton == displayed, let router = store.scannerRouter else {
            if displayed.version == version { loseReview() }
            return
        }
        let held: AssistantSettingsRequest
        let intent: AssistantDesk.Intent
        if let request {
            held = request
            // A further attempt requires reopening, even if the desk
            // remains retryable on the same connection.
            retried = true
            held.asked = nil
            intent = .retry(operationID: request.operation.operationID)
        } else {
            held = AssistantSettingsRequest(scope: scope, operation: displayed.operation)
            held.asked = scope.access
            held.before = store.aiReport(for: scope.main)?.newest
            flow.reserve(held)
            request = held
            intent = .submit(held.operation)
        }
        held.sending = true
        outdated = false
        cancelReview()
        let admitted = await router.assistantIntent(intent, using: scope.access)
        // Never translate transport admission into a result. The request
        // may outlive this sheet. Only its original reservation is updated.
        held.refused = !admitted
        held.sending = false
    }

    func takeCompletion() -> Completion? {
        guard active, !delivered, let result, result.code == .applied, let request else { return nil }
        delivered = true
        return Completion(scope: scope, operation: request.operation, result: result)
    }
}
