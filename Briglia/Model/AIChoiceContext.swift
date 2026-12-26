import BrigliaLink
import Foundation

/// A sheet cannot acquire authority by following the selection, even on A → B → A.
struct AIChatAnchor: Equatable {
    let chat: AssistantTarget
    let navigation: AppStore.SelectionIntent

    init?(_ store: AppStore) {
        guard store.isRemote, !store.isRecording, let target = store.target, target.place != nil,
              target.pairing != nil, target.chat != nil, store.standsInChat(target),
              store.current?.chatTarget == target else { return nil }
        chat = target
        navigation = store.selection
    }

    func visible(in store: AppStore) -> Bool { self == AIChatAnchor(store) }
}

/// The creation form can be opened from a different conversation. Only the
/// main link supplies its suggestions. It can never receive a pick from it.
struct AIChoiceContext: Equatable {
    let source: AssistantTarget
    let access: AssistantDesk.Access
    let snapshot: PickerSnapshot
    let creationRevision: Int64?
    private let navigation: AppStore.SelectionIntent
    private let visibleChat: AssistantTarget?

    static func chat(_ anchor: AIChatAnchor, in store: AppStore) -> Self? {
        guard anchor.visible(in: store), let report = store.aiReport(for: anchor.chat),
              let access = report.access, let snapshot = report.picker else { return nil }
        let context = Self(source: anchor.chat, access: access, snapshot: snapshot, creationRevision: nil,
                           navigation: anchor.navigation, visibleChat: anchor.chat)
        return context.current(in: store) == nil ? nil : context
    }

    static func creation(main: AssistantTarget, using access: AssistantDesk.Access,
                         revision: Int64, in store: AppStore) -> Self? {
        guard let snapshot = store.aiReport(for: main)?.picker, snapshot.context.target.isMain else { return nil }
        let context = Self(source: main, access: access, snapshot: snapshot, creationRevision: revision,
                           navigation: store.selection, visibleChat: store.target)
        return context.current(in: store) == nil ? nil : context
    }

    /// A later reading may settle a request, but cannot authorize this draft.
    func reading(in store: AppStore) -> AssistantDesk.Report? {
        guard store.selection == navigation, store.target == visibleChat,
              creationRevision != nil || (store.standsInChat(source) && !store.isRecording),
              let report = store.aiReport(for: source), report.access?.owner == access.owner,
              snapshot.context.target.key?.hex == source.assistant else { return nil }
        if let latest = report.picker?.context {
            guard latest.computer == snapshot.context.computer, latest.target == snapshot.context.target else { return nil }
        }
        if let directory = report.directory {
            guard directory.computer == snapshot.context.computer,
                  directory.entries.first?.identity == snapshot.context.target else { return nil }
        }
        if let creationRevision {
            guard report.directory?.revision == creationRevision, report.directory?.canCreate == true else { return nil }
        }
        return report
    }

    /// Nothing is known just now: no contact, or the list is on its way.
    func waiting(in store: AppStore) -> Bool {
        guard store.selection == navigation, store.target == visibleChat else { return false }
        guard let report = store.aiReport(for: source) else { return true }
        return report.refreshing && report.access?.owner == access.owner
    }

    /// A newer reading of the same assistant for the same use.
    func follows(_ old: Self) -> Bool {
        source == old.source && access.owner == old.access.owner && navigation == old.navigation &&
            visibleChat == old.visibleChat && (creationRevision == nil) == (old.creationRevision == nil) &&
            snapshot.context.computer == old.snapshot.context.computer &&
            snapshot.context.target == old.snapshot.context.target
    }

    func current(in store: AppStore) -> AssistantDesk.Report? {
        guard let report = reading(in: store), report.access == access, report.picker == snapshot else { return nil }
        return report
    }

    var active: PickerProvider? { snapshot.providers.first { $0.id == snapshot.active } }

    func permits(_ intent: AssistantDesk.Intent, in store: AppStore) -> Bool {
        guard let report = reading(in: store), report.access == access else { return false }
        guard report.picker == snapshot else {
            if case .refresh = intent { return report.picker == nil && report.hosts?.failure == .stale }
            return false
        }
        switch intent {
        case .refresh: return true
        case .hosts(let query): return query.context == snapshot.context
        case .submit(let operation):
            guard creationRevision == nil, case .pick(let choice) = operation.action,
                  report.pending == nil, report.deferred == nil, report.enrolling == nil,
                  snapshot.change?.status != .pending else { return false }
            if choice.selection.provider == "openrouter" {
                guard report.lookingUp == nil, let hosts = report.hosts else { return false }
                return operation.matches(snapshot, listing: hosts)
            }
            return operation.matches(snapshot)
        case .retry(let id):
            guard creationRevision == nil, report.retryable, let pending = report.pending,
                  pending.operationID == id else { return false }
            return AIChoiceRequest(pending, context: self) != nil
        }
    }

    func outstanding(in report: AssistantDesk.Report) -> AIChoiceRequest? {
        for case let operation? in [report.pending, report.deferred] {
            if let request = AIChoiceRequest(operation, context: self) { return request }
        }
        return nil
    }

    func pendingStatus(in report: AssistantDesk.Report) -> AIChoiceRequest.Status? {
        guard creationRevision == nil, let pending = snapshot.change, pending.status == .pending else { return nil }
        guard report.access?.owner == access.owner else { return .unconfirmed }
        guard let change = report.picker?.change else { return report.refreshing ? .pending : .unconfirmed }
        guard report.picker?.context.computer == snapshot.context.computer,
              report.picker?.context.target == snapshot.context.target,
              change.operationID == pending.operationID, change.selection == pending.selection else { return .unconfirmed }
        return AIChoiceRequest.Status(change.status)
    }
}

/// Keep the evidence for a custom model or company until the form builds
/// .create. The form must still pass its original access to the link.
struct AICreationChoice {
    let context: AIChoiceContext
    let choice: AssistantOperation.Choice
    let listing: PickerHosts?

    /// The same choice on a newer list that still offers it. OpenRouter's
    /// hosts have to be looked up again.
    func renewed(on fresh: AIChoiceContext) -> Self? {
        guard choice.selection.provider != "openrouter", fresh.snapshot.accepts(choice.selection),
              let same = try? AssistantOperation.Choice(basis: fresh.snapshot.context.basis,
                                                        selection: choice.selection) else { return nil }
        return Self(context: fresh, choice: same, listing: nil)
    }

    func valid(in store: AppStore) -> Bool {
        guard context.creationRevision != nil, let report = context.current(in: store),
              report.pending == nil, report.enrolling == nil,
              choice.basis == context.snapshot.context.basis else { return false }
        if choice.selection.provider == "openrouter" {
            guard let listing, report.hosts == listing, report.lookingUp == nil else { return false }
        }
        return context.snapshot.accepts(choice.selection, listing: listing)
    }
}

struct AIChoiceRequest: Equatable {
    enum Status: Equatable {
        case sending, pending, applied, stale, failed, unconfirmed

        init(_ value: PickerSnapshot.Change.Status) {
            switch value {
            case .applied: self = .applied
            case .pending: self = .pending
            case .stale: self = .stale
            case .failed: self = .failed
            }
        }
    }

    let access: AssistantDesk.Access
    let operation: AssistantOperation
    let choice: AssistantOperation.Choice

    init?(_ operation: AssistantOperation, context: AIChoiceContext) {
        guard case .pick(let choice) = operation.action, context.creationRevision == nil,
              operation.target == context.snapshot.context.target,
              operation.computer == context.snapshot.context.computer else { return nil }
        self.access = context.access
        self.operation = operation
        self.choice = choice
    }

    func status(in report: AssistantDesk.Report) -> Status {
        guard report.access?.owner == access.owner else { return .unconfirmed }
        if let context = report.picker?.context {
            guard context.target == operation.target, context.computer == operation.computer else { return .unconfirmed }
        }
        if let pending = report.pending, pending.operationID == operation.operationID {
            return pending == operation ? .sending : .unconfirmed
        }
        if let deferred = report.deferred, deferred.operationID == operation.operationID,
           deferred != operation { return .unconfirmed }
        let change = report.picker?.change
        let sameID = change?.operationID == operation.operationID
        if sameID && change?.selection != choice.selection { return .unconfirmed }
        if let receipt = report.receipt, receipt.operationID == operation.operationID {
            guard receipt.matches(operation) else { return .unconfirmed }
            switch receipt.code {
            case .applied: return .applied
            case .pending: break // Only the matching later snapshot settles a deferred pick.
            case .stale, .conflict, .expired: return .stale
            default: return .failed
            }
        }
        if let change, sameID { return Status(change.status) }
        return report.deferred == operation ? .pending : .unconfirmed
    }
}

struct AIChoiceEntry: Equatable {
    let anchor: AIChatAnchor
    let context: AIChoiceContext?
    let label: AIChoiceLabel?
    let request: AIChoiceRequest?
    let status: AIChoiceRequest.Status?
    let refreshing: Bool
    /// The AI choices are about to be there again: a tap waits for them.
    let waiting: Bool
    /// The label comes from the computer's settings, not from its AI choices.
    let older: Bool

    /// `last`: what the line showed before. It keeps showing that after a lost
    /// connection, until the computer has answered again. Only the words:
    /// nothing can be chosen without a `context`.
    init?(store: AppStore, after last: Self? = nil) {
        guard let anchor = AIChatAnchor(store), let place = anchor.chat.place else { return nil }
        self.anchor = anchor
        let report = store.aiReport(for: anchor.chat)
        let captured = AIChoiceContext.chat(anchor, in: store)
        context = captured
        let kept = captured == nil && last?.anchor == anchor && last?.label != nil && last?.refreshing == false ? last : nil
        // At the same moment as the header, it stops being only a moment.
        let away = store.current?.state.isOffline == true || store.current?.state == .connecting
        waiting = kept?.older == false && !away && (report == nil || report?.choices == .asked)
        refreshing = captured == nil && report?.refreshing == true && kept == nil
        if let kept, report == nil || report?.choices != .answered {
            older = kept.older
            label = older ? AIChoiceLabel(legacy: store.remote) ?? kept.label : kept.label
            request = nil
            status = kept.status
            return
        }
        older = captured == nil
        let local = store.aiRequests[place]
        if let context = captured, let report {
            label = AIChoiceLabel(context.active)
            let tracked = context.outstanding(in: report) ?? (local?.access == context.access ? local : nil)
            request = tracked
            if let tracked {
                status = tracked.status(in: report)
            } else if let local, report.receipt?.matches(local.operation) == true,
                      context.snapshot.change?.operationID == local.operation.operationID || context.snapshot.change == nil {
                status = local.status(in: report)
            } else if let change = context.snapshot.change {
                status = AIChoiceRequest.Status(change.status)
            } else {
                status = nil
            }
        } else {
            label = AIChoiceLabel(legacy: store.remote)
            request = nil
            if let local, let report, report.refreshing, report.picker == nil,
               report.access?.owner == local.access.owner, local.operation.target.key?.hex == anchor.chat.assistant {
                status = local.status(in: report)
            } else {
                status = nil
            }
        }
    }
}

/// What the line showed last, and a tap on it while its AI choices are about
/// to be there again.
struct AIChoiceLine {
    private(set) var last: AIChoiceEntry?
    private var tapped: AIChatAnchor?

    /// True: its page can open now. Otherwise it opens with the choices.
    mutating func tap(_ entry: AIChoiceEntry) -> Bool {
        tapped = entry.waiting ? entry.anchor : nil
        return !entry.waiting
    }

    /// True: the page of the tap before can open now.
    mutating func follow(_ entry: AIChoiceEntry) -> Bool {
        last = entry
        guard let anchor = tapped, !entry.waiting else { return false }
        tapped = nil
        return anchor == entry.anchor
    }

    mutating func leave() { tapped = nil }
}

/// A pending choice can first be visible after the assistant has finished.
/// Another answer brings another reading and basis, so neither of them
/// identifies a new pending choice.
final class AIChoiceRefresh {
    fileprivate struct Pick: Equatable {
        let anchor: AIChatAnchor
        let owner: AssistantJournal.Owner
        let computer: LinkPublicKey
        let target: AssistantIdentity
        let operationID: String
        let selection: PickerSelection
    }

    struct Trigger: Equatable {
        fileprivate let pick: Pick
        fileprivate let context: AIChoiceContext
        fileprivate let state: AssistantPanel.State
        private let rowID: AssistantPanel.Row.ID

        @MainActor
        init?(_ entry: AIChoiceEntry, row: AssistantPanel.Row, in store: AppStore) {
            guard row.selected, row.target == entry.anchor.chat, row.state == .ready || row.state == .working,
                  entry.status == .pending, let context = entry.context, context.creationRevision == nil,
                  context.source == entry.anchor.chat, store.voiceOrigin == nil,
                  let current = store.current, !current.state.isOffline, current.state != .connecting,
                  let report = context.current(in: store), !report.refreshing, report.pending == nil,
                  !report.retryable, report.lookingUp == nil, report.enrolling == nil,
                  report.receipt?.code != .revoked, report.enrollmentResult?.code != .revoked,
                  store.scannerRouter?.isSubmitting(on: context.source.assistant) != true else { return nil }
            let basis = context.snapshot.context
            if case .member(let computer, let profile, let generation, _) = row.id {
                guard computer == basis.computer.hex, profile == basis.target.id, generation == basis.target.generation,
                      let main = store.captureChat(computer), let primary = store.aiReport(for: main),
                      !primary.revoked else { return nil }
            }
            // A main-link refresh can cancel enrollment even while the router
            // is still preparing the destination, before the desk sees it.
            if store.scannerRouter != nil, let directory = report.directory {
                for member in directory.entries where AutomaticEnrollment.Request.reachable(member) {
                    guard let key = member.identity.key, store.captureChat(key.hex)?.pairing != nil else { return nil }
                }
            }
            let operationID: String
            let selection: PickerSelection
            if let deferred = report.deferred {
                guard let request = entry.request, request.operation == deferred else { return nil }
                operationID = deferred.operationID
                selection = request.choice.selection
            } else {
                guard let change = context.snapshot.change, change.status == .pending else { return nil }
                operationID = change.operationID
                selection = change.selection
            }
            pick = Pick(anchor: entry.anchor, owner: context.access.owner, computer: basis.computer,
                        target: basis.target, operationID: operationID, selection: selection)
            self.context = context
            state = row.state
            rowID = row.id
        }
    }

    private var last: Pick?

    @MainActor
    func observe(_ trigger: Trigger, in store: AppStore) async {
        guard !Task.isCancelled, let entry = AIChoiceEntry(store: store),
              let row = AssistantPanel(assistants: store.assistants, selected: store.target,
                                       computers: store.pairedComputers).current,
              Trigger(entry, row: row, in: store) == trigger else { return }
        if trigger.state == .working {
            last = nil
            return
        }
        guard last != trigger.pick else { return }
        // Consume before suspension. Admission or refusal cannot settle a pick.
        last = trigger.pick
        _ = await store.sendAIIntent(.refresh, from: trigger.context)
    }
}

struct AIChoiceLabel: Equatable {
    let model: String
    let effort: PickerEffort?

    init?(_ provider: PickerProvider?) {
        guard let provider, let row = provider.models.first(where: { $0.id == provider.model }) else { return nil }
        model = provider.modelTitle(row)
        effort = provider.effort
    }

    /// A choice, under the name its list shows for the model. One typed by
    /// hand has no other name.
    init(_ selection: PickerSelection, in snapshot: PickerSnapshot) {
        let provider = snapshot.providers.first { $0.id == selection.provider }
        let row = provider?.models.first { $0.id == selection.model }
        model = row.flatMap { provider?.modelTitle($0) } ?? selection.model
        effort = selection.effort
    }

    /// The legacy settings mapper supplies a default effort for missing
    /// data. Use the actual route here and only display a safe model label.
    init?(legacy: RemoteView?) {
        guard let legacy, legacy.loaded, let id = legacy.route.model,
              !id.isEmpty, id.utf8.count <= 300, id.utf8.allSatisfy({ (0x21...0x7e).contains($0) }),
              !id.contains("://"), !id.contains("?"), !id.contains("#"), !id.lowercased().hasPrefix("sk-") else { return nil }
        let label = legacy.models.first { $0.id == id }?.name ?? id
        guard !label.isEmpty, label.utf8.count <= 300,
              label.rangeOfCharacter(from: .controlCharacters) == nil,
              !label.contains("://"), !label.contains("?"), !label.lowercased().hasPrefix("sk-") else { return nil }
        model = label
        effort = legacy.route.effort.flatMap(PickerEffort.init(rawValue:))
    }
}

extension PickerProvider {
    func modelTitle(_ row: PickerModel) -> String {
        let duplicate = models.contains { $0.id != row.id && $0.label == row.label }
        return duplicate ? row.label + " · " + row.id : row.label
    }
}
