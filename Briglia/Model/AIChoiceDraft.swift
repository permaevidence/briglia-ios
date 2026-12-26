import BrigliaLink
import Foundation
import Observation

@MainActor @Observable
final class AIChoiceDraft {
    struct Lookup: Equatable {
        let id = UUID()
        let query: PickerHostQuery
    }

    enum Hosts: Equatable {
        case none, invalid, loading, failed, stale, ready(PickerHosts)
    }

    let context: AIChoiceContext
    private(set) var provider: PickerProvider?
    private(set) var modelID = ""
    private(set) var custom = false
    private(set) var effort: PickerEffort?
    private(set) var host: PickerHost?
    private(set) var lookup: Lookup?
    private(set) var hosts = Hosts.none
    private var started: UUID?
    private var sawInquiry = false
    private var admitted = false
    /// The hosts were missing in the first answer.
    private(set) var repeated = false
    private(set) var request: AIChoiceRequest?
    private(set) var rejection: AIChoiceRequest.Status?
    private(set) var submitting = false
    private(set) var returned = false
    /// The newer list does not offer all that was chosen before.
    private(set) var changed = false
    @ObservationIgnored private var kept: (effort: PickerEffort?, host: PickerHost?)?
    var visible = false

    init(context: AIChoiceContext, request: AIChoiceRequest? = nil) {
        self.context = context
        if let active = context.active { selectProvider(active.id) }
        self.request = request
    }

    /// The same choice on a newer list, as far as that still offers it.
    /// OpenRouter's hosts are looked up again before it can be used.
    func renewed(on fresh: AIChoiceContext) -> AIChoiceDraft {
        let next = AIChoiceDraft(context: fresh)
        next.visible = visible
        next.changed = changed
        let active = context.active
        let chosen = self.chosen
        // Nothing was changed here: show what is in use now.
        guard let provider, provider.id != active?.id || modelID != active?.model || chosen.effort != active?.effort ||
                chosen.host != saved?.host else { return next }
        next.selectProvider(provider.id)
        if custom { next.enterModel(modelID) } else { next.selectModel(modelID) }
        if let effort = chosen.effort { next.selectEffort(effort) }
        let lost = next.provider?.id != provider.id || next.modelID != modelID || (next.saved != nil && next.effort != chosen.effort)
        if lost { next.changed = true } else if next.isRouter { next.kept = chosen }
        return next
    }

    /// What was chosen, also while it waits for the hosts' answer.
    private var chosen: (effort: PickerEffort?, host: PickerHost?) {
        guard let kept else { return (effort, host) }
        return (saved == nil ? kept.effort : effort, kept.host)
    }

    /// "Try again" after the hosts could not be read: the choice stays.
    func lookUpAgain() {
        guard !locked else { return }
        let chosen = self.chosen
        resetProposal()
        if let effort = chosen.effort { selectEffort(effort) }
        kept = chosen
    }

    var locked: Bool { request != nil || returned || rejection != nil }
    var isRouter: Bool { provider?.id == "openrouter" }
    var listing: PickerHosts? {
        if case .ready(let value) = hosts { return value }
        return nil
    }
    private var saved: PickerModel? { provider?.models.first { $0.id == modelID } }
    var model: PickerModel? { saved ?? listing?.model }

    func selectProvider(_ id: String) {
        guard !locked, let row = context.snapshot.providers.first(where: { $0.id == id }) else { return }
        provider = row
        selectModel(row.model)
    }

    func selectModel(_ id: String) {
        guard !locked, let row = provider?.models.first(where: { $0.id == id }) else { return }
        custom = false
        modelID = row.id
        resetProposal()
    }

    /// The same ID, which the field writes once more when the keyboard closes,
    /// keeps what was chosen for it.
    func enterModel(_ id: String) {
        guard !locked, isRouter, !custom || !id.utf8.elementsEqual(modelID.utf8) else { return }
        custom = true
        modelID = id
        resetProposal()
    }

    func resetProposal() {
        guard !locked else { return }
        kept = nil
        started = nil
        sawInquiry = false
        admitted = false
        repeated = false
        lookup = nil
        hosts = .none
        host = saved?.host
        effort = saved?.id == provider?.model ? provider?.effort : saved?.defaultEffort
        guard isRouter else { return }
        guard let query = try? PickerHostQuery(context: context.snapshot.context, model: modelID),
              !modelID.lowercased().hasPrefix("sk-") else {
            hosts = .invalid
            return
        }
        lookup = Lookup(query: query)
        hosts = .loading
    }

    func selectEffort(_ value: PickerEffort) {
        guard !locked, model?.efforts.contains(value) == true else { return }
        effort = value
    }

    var hostChoices: [PickerHost] {
        guard let listing, let model = listing.model else { return [] }
        var result: [PickerHost] = [.automatic]
        if model.preset != nil { result.append(.preset) }
        if model.host == .remembered { result.append(.remembered) }
        if case .company(let slug)? = model.host, !listing.rows.contains(where: { $0.slug == slug }) {
            result.append(.company(slug))
        }
        return result + listing.rows.map { .company($0.slug) }
    }

    func selectHost(_ value: PickerHost) {
        guard !locked, hostChoices.contains(value) else { return }
        host = value
    }

    /// The desk clears its last listing when it admits a query. Observe
    /// that handoff before accepting an identical cached result (A → B → A).
    func ask(_ ticket: Lookup, in store: AppStore) async {
        guard visible, !locked, lookup == ticket, started == nil, !Task.isCancelled,
              let before = context.current(in: store) else { return }
        started = ticket.id
        let sent = await store.sendAIIntent(.hosts(ticket.query), from: context)
        guard lookup == ticket, !locked else { return }
        guard sent, let latest = context.reading(in: store), latest.access == context.access else {
            hosts = .failed
            return
        }
        admitted = true
        if latest.hosts != before.hosts { sawInquiry = true }
        observe(latest)
    }

    func observe(_ report: AssistantDesk.Report?) {
        guard !locked, let lookup, started == lookup.id, let report else { return }
        guard report.access == context.access, report.picker == context.snapshot else {
            hosts = .stale
            return
        }
        if case .ready(let accepted) = hosts {
            if report.lookingUp != nil || report.hosts != accepted { hosts = .stale }
            return
        }
        guard hosts == .loading else { return }
        if report.lookingUp == lookup.query, report.hosts == nil {
            sawInquiry = true
            return
        }
        guard admitted, sawInquiry else { return }
        // Something may have been in the computer's way for a moment. Asked
        // once more, as long as this page is open with this choice.
        if report.hostsMissing, !repeated {
            repeated = true
            started = nil
            sawInquiry = false
            admitted = false
            self.lookup = Lookup(query: lookup.query)
            return
        }
        guard report.lookingUp == nil, let reply = report.hosts, reply.query == lookup.query else {
            hosts = .failed
            return
        }
        if reply.failure == .stale { hosts = .stale; return }
        guard reply.failure == nil, let row = reply.model, row.id == modelID,
              saved == nil || row == saved else { hosts = .failed; return }
        if saved == nil {
            effort = row.defaultEffort
            host = row.host
        }
        hosts = .ready(reply)
        if let kept {
            if saved == nil, let effort = kept.effort { selectEffort(effort) }
            if let host = kept.host { selectHost(host) }
            if kept.host != nil && host != kept.host || saved == nil && kept.effort != nil && effort != kept.effort { changed = true }
            self.kept = nil
        }
    }

    func timeout(_ ticket: Lookup) {
        if lookup == ticket, hosts == .loading { hosts = .failed }
    }

    private func selection(in report: AssistantDesk.Report) -> PickerSelection? {
        guard let provider, let model, let effort, report.pending == nil, report.enrolling == nil else { return nil }
        if isRouter {
            guard let listing, report.lookingUp == nil, report.hosts == listing,
                  listing.query == lookup?.query, listing.model == model else { return nil }
        }
        guard let value = try? PickerSelection(provider: provider.id, model: model.id, effort: effort, host: host),
              context.snapshot.accepts(value, listing: listing) else { return nil }
        if context.creationRevision == nil {
            guard report.deferred == nil, context.snapshot.change?.status != .pending else { return nil }
            if context.snapshot.active == provider.id, provider.model == model.id,
               provider.effort == effort, model.host == host { return nil }
        }
        return value
    }

    func candidate(in store: AppStore) -> AssistantOperation.Choice? {
        guard visible, !locked, let report = context.current(in: store),
              let selection = selection(in: report) else { return nil }
        if let place = context.source.place, store.aiRequests[place]?.access == context.access { return nil }
        return try? .init(basis: context.snapshot.context.basis, selection: selection)
    }

    func chooseForCreation(_ displayed: AssistantOperation.Choice, in store: AppStore) -> AICreationChoice? {
        guard context.creationRevision != nil, candidate(in: store) == displayed else { return nil }
        let result = AICreationChoice(context: context, choice: displayed, listing: listing)
        guard result.valid(in: store) else { return nil }
        returned = true
        return result
    }

    /// The button passes the exact value it displayed. Lock it on the main
    /// actor before the first suspension. Admission alone is never success.
    func apply(_ displayed: AssistantOperation.Choice, in store: AppStore,
               operationID: String = UUID().uuidString) async {
        guard !Task.isCancelled, !locked, context.creationRevision == nil, visible else { return }
        let basis = context.snapshot.context
        guard let place = context.source.place, candidate(in: store) == displayed else {
            rejection = .stale
            return
        }
        guard let op = try? AssistantOperation(operationID: operationID, computer: basis.computer, target: basis.target,
                                               revision: nil, action: .pick(displayed)),
              op.matches(context.snapshot, listing: listing), let pick = AIChoiceRequest(op, context: context) else {
            rejection = .failed
            return
        }
        submitting = true
        request = pick
        store.aiRequests[place] = pick
        let sent = await store.sendAIIntent(.submit(op), from: context)
        submitting = false
        if !sent, store.aiRequests[place] == pick {
            store.aiRequests[place] = nil
            // No answer is not another answer.
            let answered = context.reading(in: store).map { $0.picker != nil } ?? true
            rejection = answered && context.current(in: store) == nil ? .stale : .failed
        }
    }
}
