import BrigliaLink
import Foundation
import os

#if canImport(XCTest)
/// Model tests provide the issuer only. Never substitute one for a host,
/// or let the fixture select an application destination.
protocol FirstKeyFixture: EnrollmentPeer {
    var slot: LinkSlot { get }
    @MainActor func issue(_ target: AssistantIdentity, using access: AssistantDesk.Access,
                          intent: EnrollmentIntent,
                          resolve: @MainActor (AssistantOperationResult) async -> AssistantLinkRouter.FirstKeyRoute?) async -> Bool
}
#endif

/// Main-thread seam, like AssistantLink. One owner per host for the life of
/// the app, unless its chat can't be read and the user forgets it. A change
/// of selection never opens, closes or retargets a host.
final class AssistantLinkRouter: AssistantLink {
    struct Endpoint {
        let link: AssistantLink
        var foreground: @MainActor () -> Void = {}
        var background: @MainActor () -> Void = {}
        /// The exact active owner, or nil to withdraw it. No address or
        /// transport object crosses the routing seam.
        var activeOwner: (@MainActor (Target?) -> Void)?
    }

    struct Factory {
        var slots: @MainActor () throws -> [LinkSlot]
        var open: @MainActor (LinkSlot) throws -> Endpoint
        /// Check the durable association too. A chat being deleted, an
        /// interrupted request or a failed shelf read can hide it from UI.
        /// Return nil only for a verified new identity.
        var association: @MainActor (LinkPublicKey) throws -> LinkSlot?
        var reserve: @MainActor (LinkPublicKey) throws -> LinkSlot
        /// The same question for automatic enrollment. Nil: assistants
        /// without a key are not asked for one.
        var enrollmentAssociation: (@MainActor (LinkPublicKey) throws -> LinkSlot?)?
        /// Where the list of a removal in progress is kept. Nil: "Remove
        /// this computer" is not offered.
        var removals: URL? = nil
        /// Ends the host of a chat that can't be read, then deletes what is
        /// left of it. Nil: that is not offered.
        var close: (@MainActor (AssistantLink) async -> Bool)? = nil
        var forget: (@MainActor (LinkSlot) throws -> Void)? = nil
    }

    /// Retain this value across an await, never the resolved child. The
    /// endpoint token also prevents reuse across owners / host lifetimes.
    struct Target: Equatable {
        let assistant: String
        let pairing: String
        let chat: String
        let generation: Int
        fileprivate let source: UUID
    }

    private struct Source {
        let slot: LinkSlot
        let endpoint: Endpoint
        let token = UUID()
        var link: AssistantLink { endpoint.link }
    }

    private struct Route {
        let source: Source
        let target: Target?     // nil for a retained, disconnected chat
    }

    private let factory: Factory?
    var installationRefused: Bool { factory == nil }
    private let now: () -> Int64
    private let consent: (PairingOffer) -> Bool
    private let scanner: ScannerConsent?
    private let schedule: (@escaping @MainActor () -> Void) -> Void
    private var order: [LinkSlot] = [.legacy]
    private var sources: [LinkSlot: Source] = [:]
    private var lastClaims: [LinkSlot: Set<String>] = [:]
    private var routes: [String: Route] = [:]
    private var catalogKnown = false
    private var observingOwners = false
    private var behind = false
    private var acknowledgedFailure = false
    private(set) var unavailableSlots: Set<LinkSlot> = []
    private(set) var ambiguousIDs: Set<String> = []
    /// The unavailable ones that stay so after several attempts.
    private(set) var unreadableSlots: [LinkSlot] = []
    private(set) var assistants: [Assistant] = []
    /// Everything is known. What concerns one assistant asks `mayHold`.
    private(set) var stateKnown = false
    var onChange: (() -> Void)?

    /// Consent must refer to this exact scanned offer. The default admits
    /// none. Inherited access has a separate, explicitly activated path.
    @MainActor
    convenience init(factory: Factory, now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970) },
         consent: @escaping (PairingOffer) -> Bool = { _ in false },
         scanner: ScannerConsent? = nil,
         schedule: @escaping (@escaping @MainActor () -> Void) -> Void = { work in
             DispatchQueue.main.async { work() }
         }) {
        self.init(installed: factory, now: now, consent: consent, scanner: scanner, schedule: schedule)
        recover()
    }

    /// The nonoptional scene API can report a conflict through its usual
    /// unavailable notice. It cannot acquire hosts, even on foreground.
    @MainActor
    static func refusedInstallation() -> AssistantLinkRouter {
        AssistantLinkRouter(installed: nil, now: { 0 }, consent: { _ in false },
                            scanner: nil, schedule: { _ in })
    }

    /// Its own label: with `factory:` the initializer above would call itself.
    private init(installed factory: Factory?, now: @escaping () -> Int64,
                 consent: @escaping (PairingOffer) -> Bool, scanner: ScannerConsent?,
                 schedule: @escaping (@escaping @MainActor () -> Void) -> Void) {
        self.factory = factory
        self.now = now
        self.consent = consent
        self.scanner = scanner
        self.schedule = schedule
        removals = ComputerRemovals(file: factory?.removals)
    }

    /// The catalog only grows, except by `forgetUnreadable`. Never treat a
    /// failed or partial listing as evidence of removal. Retry failed opens
    /// without replacing live hosts.
    @MainActor
    func recover() {
        guard let factory else { return }
        if enrollment.current?.firstKey == true { enrollment.current?.intent.cancel() }
        catalogKnown = false
        if let slots = try? factory.slots(), slots.first == .legacy,
           Set(slots).count == slots.count, Set(order).isSubset(of: Set(slots)) {
            order = slots
            catalogKnown = true
        }
        for slot in order where sources[slot] == nil && (catalogKnown || slot == .legacy) {
            _ = try? open(slot)
        }
        changed()
    }

    @MainActor
    private func open(_ slot: LinkSlot) throws -> Source {
        guard let factory else { throw LinkSlotFactory.Failure.unavailable }
        let endpoint = try factory.open(slot)
        guard sources[slot] == nil, endpoint.link.onChange == nil,
              !sources.values.contains(where: { $0.link === endpoint.link }) else {
            throw LinkSlotFactory.Failure.inconsistentSlot
        }
        let source = Source(slot: slot, endpoint: endpoint)
        sources[slot] = source
        endpoint.link.onChange = { [weak self] in
            guard let self else { return }
            self.changed()
            if let request = self.attempt, request.source?.slot == slot, let resume = request.firstReport {
                request.firstReport = nil
                resume()
            }
        }
        if behind { endpoint.background() }
        return source
    }

    @MainActor
    func foreground() {
        behind = false
        enrollment.askSoon()
        let existing = orderedSources
        recover()
        // Newly opened hosts already start in front.
        for source in existing { source.endpoint.foreground() }
        removals.retry(self)
    }

    @MainActor
    func background() {
        behind = true
        enrollment.current?.intent.cancel()
        enrollment.update(self, now: now())
        for source in orderedSources { source.endpoint.background() }
    }

    private var orderedSources: [Source] { order.compactMap { sources[$0] } }

    @MainActor
    func observeActiveOwners() {
        guard !observingOwners else { return }
        observingOwners = true
        reportOwners()
    }

    @MainActor
    private func reportOwners() {
        guard observingOwners else { return }
        // Slot zero can also own archived identities. Wait for its first
        // readable report before admitting another slot, unless there will
        // be none. A failed open of an additional slot reserves only that
        // slot's authenticated ID.
        var active: [LinkSlot: Target] = [:]
        if catalogKnown, lastClaims[.legacy] != nil || unreadableSlots.contains(.legacy) {
            for (id, route) in routes where !unavailableSlots.contains(route.source.slot) {
                if let target = capture(id), target.source == route.source.token {
                    active[route.source.slot] = target
                }
            }
        }
        for source in orderedSources {
            source.endpoint.activeOwner?(active[source.slot])
        }
    }

    /// Rows, including slot zero's archives, already have the authenticated
    /// public key as their ID. Do not prefix or translate it or the chat ID.
    /// Reserve every catalog identity even before its first report, and
    /// even if the corresponding store failed to open.
    @MainActor
    private func changed() {
        let previousUnavailable = unavailableSlots
        let previousAmbiguity = ambiguousIDs
        unavailableSlots = []
        ambiguousIDs = []
        var owners: [String: LinkSlot] = [:]
        for slot in order {
            if let key = slot.assistant { owners[key.hex] = slot }
        }
        var rows: [Assistant] = []
        routes = [:]
        for slot in order {
            guard let source = sources[slot], source.link.stateKnown else {
                unavailableSlots.insert(slot)
                continue
            }
            let link = source.link
            let reported = link.assistants
            let ids = Set(reported.map(\.id))
            lastClaims[slot] = ids
            guard ids.count == reported.count,
                  reported.filter({ !$0.state.isDisconnected }).count <= 1,
                  slot.assistant.map({ ids.isSubset(of: [$0.hex]) }) ?? true else {
                ambiguousIDs.formUnion(ids)
                unavailableSlots.insert(slot)
                continue
            }
            for row in reported {
                let id = row.id
                guard slot != .legacy || Self.isKey(id) else {
                    ambiguousIDs.insert(id)
                    unavailableSlots.insert(slot)
                    continue
                }
                let pairing = link.pairingID(for: id)
                let chat = link.chatID(for: id)
                let target: Target?
                if row.state.isDisconnected, pairing == nil, chat == nil {
                    target = nil
                } else if !row.state.isDisconnected, let pairing, !pairing.isEmpty, let chat, !chat.isEmpty {
                    target = Target(assistant: id, pairing: pairing, chat: chat,
                                    generation: link.composerGeneration(for: id), source: source.token)
                } else {
                    unavailableSlots.insert(slot)
                    continue
                }
                routes[id] = Route(source: source, target: target)
                rows.append(row)
            }
        }
        // A read failure is not a release of ownership. Keep conflicts
        // quarantined until the affected host has actually reported again.
        for (slot, ids) in lastClaims {
            for id in ids {
                if let owner = owners[id], owner != slot { ambiguousIDs.insert(id) }
                owners[id] = slot
            }
        }
        for id in ambiguousIDs { routes[id] = nil }
        rows.removeAll { ambiguousIDs.contains($0.id) }
        assistants = rows.filter { !$0.state.isDisconnected } + rows.filter { $0.state.isDisconnected }
        stateKnown = catalogKnown && unavailableSlots.isEmpty && ambiguousIDs.isEmpty
        unreadableSlots = !catalogKnown ? [] : order.filter { slot in
            guard let source = sources[slot] else { return true }
            return (source.link as? AssistantEnrollmentEndpoint)?.enrollmentFront?.snapshot.unreadable == true
        }
        enrollment.update(self, now: now())
        if stateKnown || previousUnavailable != unavailableSlots || previousAmbiguity != ambiguousIDs {
            acknowledgedFailure = false
        }
        reportOwners()
        onChange?()
        removals.advance(self)
    }

    private static func isKey(_ id: String) -> Bool {
        (try? LinkPublicKey(hex: id))?.hex == id
    }

    /// Could the chat with this assistant be one that can't be read just
    /// now? An additional slot holds its own assistant only. Slot zero can
    /// hold anybody's. Nil: an assistant whose key is not known yet.
    func mayHold(_ id: String?) -> Bool {
        guard catalogKnown, !unavailableSlots.contains(.legacy) else { return true }
        guard let id else { return false }
        return ambiguousIDs.contains(id) || unavailableSlots.contains { $0.assistant?.hex == id }
    }

    /// The scanner says itself what is wrong with one computer. Only a
    /// start that is not over yet keeps it closed.
    var canScan: Bool { catalogKnown && (!unavailableSlots.contains(.legacy) || unreadableSlots.contains(.legacy)) }

    private func route(_ id: String) -> Route? {
        guard let route = routes[id], route.source.link.stateKnown else { return nil }
        let link = route.source.link
        guard link.pairingID(for: id) == route.target?.pairing,
              link.chatID(for: id) == route.target?.chat else { return nil }
        return route
    }

    func capture(_ id: String) -> Target? {
        guard let route = route(id), let target = route.target,
              target.generation == route.source.link.composerGeneration(for: id) else { return nil }
        return target
    }

    /// Resolve immediately before use on the interface thread. Use the
    /// router for provider callbacks so the answer is checked again too.
    func activeLink(for target: Target) -> AssistantLink? {
        guard capture(target.assistant) == target else { return nil }
        return routes[target.assistant]?.source.link
    }

    private func active(_ id: String) -> AssistantLink? {
        guard let route = route(id), route.target != nil else { return nil }
        return route.source.link
    }

    /// A delayed operation should capture its target when it begins and
    /// finish synchronously through this gate, independent of selection.
    @discardableResult
    func withTarget(_ target: Target, _ perform: (AssistantLink, String) -> Void) -> Bool {
        guard activeLink(for: target) != nil else { return false }
        perform(self, target.assistant)
        return true
    }

    // MARK: Pairing

    /// Nothing new comes from a computer while it is not known whether it
    /// is being removed.
    func permitsEnrollment(from main: String) -> Bool { !installationRefused && removals.known }

    private final class Attempt {
        let assistant: String
        var source: Source?
        var firstReport: (() -> Void)?
        var afterEnrollment: (@MainActor () -> Void)?
        var handedOff = false
        let finish: (PairingProblem?) -> Void
        init(_ assistant: String, _ finish: @escaping (PairingProblem?) -> Void) {
            self.assistant = assistant
            self.finish = finish
        }
    }

    private var attempt: Attempt?
    private let enrollment = AutomaticEnrollment()
    let removals: ComputerRemovals
    private var waitingActions: [CheckedContinuation<Void, Never>] = []
    /// What is being handed over for each computer. True: only a question.
    private var submitting: [String: [Bool]] = [:]

    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) {
        let payload = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Task.isCancelled else { completion(.withdrawn); return }
        guard let offer = try? PairingOffer(payload: payload) else { completion(.notACode); return }
        for relay in offer.relays {
            guard let address = RelayAddress(relay), RelayDialRule.admits(address) else {
                completion(.relay)
                return
            }
        }
        guard offer.expiresAt > now() else { completion(.expired); return }
        guard !removals.isAtWork(on: offer.assistant.hex, self) else { completion(.removing); return }
        guard attempt == nil, pairing == nil, !enrollment.owns(.additional(offer.assistant)), !installationRefused else {
            completion(.alreadyPaired)
            return
        }
        guard consent(offer), !Task.isCancelled else { completion(.withdrawn); return }
        let request = Attempt(offer.assistant.hex, completion)
        attempt = request
        enrollment.current?.intent.cancel()
        // Leave cancellation possible until the handoff. No catalog read
        // (which can repair a pending reservation) or write before then.
        let start: @MainActor () -> Void = { [weak self, weak request] in
            guard let self, let request, self.attempt === request else { return }
            self.begin(request, offer: offer, payload: payload)
        }
        if enrollment.current != nil { request.afterEnrollment = start }
        else { schedulePairing(request, start) }
    }

    /// Only a manual start may occupy the review's revocable callback.
    /// Enrollment resumes always use the underlying queue directly.
    private func schedulePairing(_ request: Attempt, _ start: @escaping @MainActor () -> Void) {
        guard let scanner else { schedule(start); return }
        // The presentation may have gone away while authorization unwound.
        guard scanner.active?.review != nil else { complete(request, .withdrawn); return }
        scanner.schedule(start, enqueue: schedule)
    }

    @MainActor
    private func begin(_ request: Attempt, offer: PairingOffer, payload: String) {
        guard !Task.isCancelled, !behind else { complete(request, .withdrawn); return }
        guard offer.expiresAt > now() else { complete(request, .expired); return }
        guard let factory, catalogKnown, pairing == nil else { complete(request, .storage); return }
        let key = offer.assistant
        let id = key.hex
        // Never a second connection beside one that can't be read.
        guard !mayHold(id) else { complete(request, .unreadable); return }
        guard active(id) == nil else { complete(request, .alreadyPaired); return }
        if let archive = routes[id], archive.source.link.assistants.contains(where: { !$0.state.isDisconnected }) {
            complete(request, .alreadyPaired)
            return
        }
        let source: Source
        do {
            guard try factory.slots() == order else { throw LinkSlotFactory.Failure.invalidCatalog }
            let existing = try factory.association(key)
            let registered = order.contains(.additional(key))
            guard registered == (existing == .additional(key)),
                  existing?.assistant == nil || existing?.assistant == key,
                  routes[id] == nil || routes[id]?.source.slot == existing else {
                throw LinkSlotFactory.Failure.inconsistentSlot
            }
            guard attempt === request, !Task.isCancelled else { complete(request, .withdrawn); return }
            guard offer.expiresAt > now() else { complete(request, .expired); return }
            if let existing {
                guard let owner = sources[existing], owner.link.stateKnown else {
                    throw LinkSlotFactory.Failure.unavailable
                }
                // A retained chat in an occupied legacy store cannot be
                // moved or paired elsewhere without splitting its history.
                guard !owner.link.assistants.contains(where: { !$0.state.isDisconnected }) else {
                    complete(request, .alreadyPaired)
                    return
                }
                source = owner
            } else {
                let slot = try factory.reserve(key)
                guard slot == .additional(key) else { throw LinkSlotFactory.Failure.inconsistentSlot }
                order.append(slot)
                source = try open(slot)
            }
        } catch {
            // Either catalog write may have succeeded. Re-read on recovery.
            catalogKnown = false
            changed()
            complete(request, .storage)
            return
        }
        request.source = source
        if !source.link.stateKnown {
            // A fresh host reports asynchronously. Do not send through
            // an unreadable host, or replay the code on later recovery.
            request.firstReport = { [weak self, weak request] in
                guard let self, let request else { return }
                self.handoff(request, offer: offer, payload: payload)
            }
            changed()
        } else {
            changed()
            handoff(request, offer: offer, payload: payload)
        }
    }

    private func handoff(_ request: Attempt, offer: PairingOffer, payload: String) {
        guard attempt === request else { return }
        guard !behind, !Task.isCancelled else { complete(request, .withdrawn); return }
        guard offer.expiresAt > now() else { complete(request, .expired); return }
        guard !mayHold(offer.assistant.hex), let source = request.source, source.link.stateKnown, pairing == nil,
              !source.link.assistants.contains(where: { !$0.state.isDisconnected }),
              routes[offer.assistant.hex].map({ $0.source.token == source.token }) ?? true else {
            complete(request, .storage)
            return
        }
        request.handedOff = true
        source.link.pair(code: payload) { [weak self, weak request] problem in
            guard let self, let request else { return }
            self.complete(request, problem)
        }
    }

    private func complete(_ request: Attempt, _ problem: PairingProblem?) {
        guard attempt === request else { return }
        attempt = nil
        request.finish(problem)
        resumeEnrollment()
    }

    private var manualSources: [Source] { orderedSources.filter { !enrollment.owns($0.slot) } }

    var pairing: PairingWait? {
        attempt?.source?.link.pairing ?? manualSources.lazy.compactMap { $0.link.pairing }.first
    }

    func cancelPairing() {
        enrollment.current?.intent.cancel()
        if let request = attempt {
            attempt = nil
            if request.handedOff { request.source?.link.cancelPairing() }
            request.finish(.withdrawn)
            resumeEnrollment()
        } else {
            manualSources.first { $0.link.pairing != nil }?.link.cancelPairing()
        }
    }

    private var removedScan: Source? {
        manualSources.first { $0.link.pairingRemoved != nil && !enrollment.removedAutomatically($0.slot) }
    }

    var pairingRemoved: String? { removedScan?.link.pairingRemoved }
    func dismissPairingRemoved() {
        removedScan?.link.dismissPairingRemoved()
    }

    var notice: String? {
        if let child = orderedSources.lazy.compactMap({ $0.link.notice }).first { return child }
        guard !acknowledgedFailure else { return nil }
        if !ambiguousIDs.isEmpty { return L("More than one chat claims the same assistant. Check the saved connections.") }
        if !catalogKnown || !unreadableSlots.isEmpty {
            return L("Some saved connections could not be opened. Try again.")
        }
        return nil
    }

    /// The chat that `notice` is about, when the user can give it up.
    var unreadableChat: LinkSlot? {
        guard factory?.forget != nil, catalogKnown, !acknowledgedFailure, ambiguousIDs.isEmpty,
              !orderedSources.contains(where: { $0.link.notice != nil }) else { return nil }
        return unreadableSlots.first
    }

    /// What the computer of a chat that can't be read calls its assistant.
    @MainActor
    func nameOfUnreadable(_ slot: LinkSlot) -> String? {
        guard let key = slot.assistant else { return nil }
        for row in assistants {
            let report = assistantOperations(for: row.id)
            let list = report?.directory ?? report?.known
            if let entry = list?.entries.first(where: { $0.identity.key == key }) { return entry.name }
        }
        return nil
    }

    /// "Try again": the question comes back if that did not help.
    @MainActor
    func retryUnreadable() async {
        foreground()
        try? await Task.sleep(for: .seconds(1))
        acknowledgedFailure = false
        onChange?()
    }

    /// "Forget" for a chat that can't be read. What fails leaves it as it
    /// was, or still unreadable: the question comes back.
    @MainActor
    func forgetUnreadable(_ slot: LinkSlot) async {
        guard let factory, let close = factory.close, let forget = factory.forget,
              catalogKnown, unreadableSlots.contains(slot) else { return }
        if let source = sources[slot] {
            guard await close(source.link), sources[slot]?.token == source.token else {
                acknowledgedFailure = false
                onChange?()
                return
            }
            source.link.onChange = nil
            sources[slot] = nil
        }
        if (try? forget(slot)) != nil {
            lastClaims[slot] = nil
            if slot != .legacy { order.removeAll { $0 == slot } }
        }
        acknowledgedFailure = false
        recover()
    }

    func dismissNotice() {
        if let source = orderedSources.first(where: { $0.link.notice != nil }) {
            source.link.dismissNotice()
        } else {
            acknowledgedFailure = true
            onChange?()
        }
    }
}

extension AssistantLinkRouter {
    // MARK: Reading and local history

    func messages(for id: String) -> [ChatMessage] { route(id)?.source.link.messages(for: id) ?? [] }
    func markRead(assistantID id: String) { route(id)?.source.link.markRead(assistantID: id) }
    func deleteChat(assistantID id: String) {
        route(id)?.source.link.deleteChat(assistantID: id)
    }
    func composerGeneration(for id: String) -> Int { route(id)?.source.link.composerGeneration(for: id) ?? 0 }
    func pairingID(for id: String) -> String? { route(id)?.target?.pairing }
    func chatID(for id: String) -> String? { route(id)?.target?.chat }
    func forget(assistantID id: String, pairing: String?) {
        guard let pairing, pairingID(for: id) == pairing else { return }
        if let target = capture(id) {
            removals.keepChat(of: target)
            enrollment.forget(target)
        }
        active(id)?.forget(assistantID: id, pairing: pairing)
        resumeEnrollment()
    }

    /// Where an assistant of a computer that is being removed is asked to
    /// go. Nil: not now (the app is behind, or its state is not known).
    @MainActor
    func removalLink(for id: String) -> ComputerRemovalEndpoint? {
        guard !behind, catalogKnown, !ambiguousIDs.contains(id), let key = try? LinkPublicKey(hex: id),
              let link = sources[order.contains(.additional(key)) ? .additional(key) : .legacy]?.link,
              link.stateKnown else { return nil }
        return link as? ComputerRemovalEndpoint
    }

    /// An assistant is being connected automatically right now: its answer
    /// can still come after the request was withdrawn.
    var isEnrolling: Bool { enrollment.current != nil || order.contains { enrollment.owns($0) } }

    /// `forget` above, for "Remove this computer".
    @MainActor
    func remove(_ member: ComputerRemovals.Member, through link: ComputerRemovalEndpoint) async -> Bool {
        let target = capture(member.assistant)
        let done = await link.remove(assistant: member.assistant, pairing: member.pairing, erase: member.erase)
        // One that is still connected must not hold up the others later.
        if done, let target, target.pairing == member.pairing { enrollment.forget(target) }
        resumeEnrollment()
        return done
    }

    // MARK: Composer and sends

    func composer(for id: String) -> ComposerState { active(id)?.composer(for: id) ?? ComposerState() }
    func compose(_ text: String, for id: String) { active(id)?.compose(text, for: id) }
    func record(_ on: Bool, for id: String) { active(id)?.record(on, for: id) }
    func setFullQuality(_ on: Bool, for id: String) { active(id)?.setFullQuality(on, for: id) }
    func attach(_ file: PickedFile, for id: String) { active(id)?.attach(file, for: id) }
    func detach(_ fileID: UUID, for id: String) { active(id)?.detach(fileID, for: id) }
    func filesLeaving(for id: String) -> Set<UUID> { active(id)?.filesLeaving(for: id) ?? [] }
    func sendComposed(to id: String, compressTooLarge: Bool) {
        active(id)?.sendComposed(to: id, compressTooLarge: compressTooLarge)
    }
    func sendRecording(_ audio: PickedFile?, to id: String, compressTooLarge: Bool, voiceOnly: Bool) {
        active(id)?.sendRecording(audio, to: id, compressTooLarge: compressTooLarge, voiceOnly: voiceOnly)
    }
    func send(_ draft: Draft, to id: String) { active(id)?.send(draft, to: id) }
    func choose(_ choice: Choice, in messageID: UUID, assistantID id: String) {
        active(id)?.choose(choice, in: messageID, assistantID: id)
    }
    func retry(_ messageID: UUID, assistantID id: String) {
        active(id)?.retry(messageID, assistantID: id)
    }

    // MARK: Remote state, settings and commands

    func status(for id: String) -> StatusSnapshot {
        active(id)?.status(for: id) ?? RemoteMapping.liveStatus(paired: false, view: nil, relaysOnline: 0, relaysTotal: 0)
    }
    func settings(for id: String) -> AssistantSettings { active(id)?.settings(for: id) ?? RemoteMapping.settings(nil) }
    func providers(for id: String) -> [ProviderOption] { active(id)?.providers(for: id) ?? [] }
    func models(for id: String, providerID: String) -> [ModelOption] {
        active(id)?.models(for: id, providerID: providerID) ?? []
    }
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { active(id)?.models(for: id, kind: kind) ?? [] }
    func relays(for id: String) -> [Relay] { active(id)?.relays(for: id) ?? [] }
    func remote(for id: String) -> RemoteView? { active(id)?.remote(for: id) }
    func refreshRemote(assistantID id: String) { active(id)?.refreshRemote(assistantID: id) }
    func hostPicker(open: Bool, assistantID id: String) { active(id)?.hostPicker(open: open, assistantID: id) }
    func hostRetry(assistantID id: String) { active(id)?.hostRetry(assistantID: id) }
    func stop(assistantID id: String) {
        active(id)?.stop(assistantID: id)
    }
    func perform(_ action: AssistantAction, assistantID id: String) {
        active(id)?.perform(action, assistantID: id)
    }
    func rename(assistantID id: String, to name: String) {
        active(id)?.rename(assistantID: id, to: name)
    }
    func update(_ settings: AssistantSettings, assistantID id: String) {
        active(id)?.update(settings, assistantID: id)
    }
    @discardableResult
    func run(_ command: PhoneCommand, assistantID id: String) -> UUID? {
        let target = capture(id)
        let tag = active(id)?.run(command, assistantID: id)
        if case .unpair = command, let tag, let target {
            removals.keepChat(of: target)
            enrollment.removing(target, tag: tag)
            resumeEnrollment()
        }
        return tag
    }
    @discardableResult
    func changeRoute(_ change: RouteChange.Change, assistantID id: String) -> UUID? {
        changeRoute(change, assistantID: id, chat: chatID(for: id))
    }
    @discardableResult
    func changeRoute(_ change: RouteChange.Change, assistantID id: String, chat: String?) -> UUID? {
        guard let chat, chatID(for: id) == chat else { return nil }
        return active(id)?.changeRoute(change, assistantID: id, chat: chat)
    }
    @discardableResult
    func act(_ ask: RemoteDesk.Ask, assistantID id: String, chat: String?) -> UUID? {
        guard let chat, chatID(for: id) == chat else { return nil }
        let target = capture(id)
        let tag = active(id)?.act(ask, assistantID: id, chat: chat)
        if case .command(.unpair) = ask, let tag, let target {
            removals.keepChat(of: target)
            enrollment.removing(target, tag: tag)
            resumeEnrollment()
        }
        return tag
    }
    @discardableResult
    func provider(_ ask: ProviderAsk, secret: String?, assistantID id: String, chat: String?) -> UUID? {
        guard let chat, chatID(for: id) == chat else { return nil }
        return active(id)?.provider(ask, secret: secret, assistantID: id, chat: chat)
    }

    func removeProvider(_ providerID: String, assistantID id: String) {
        active(id)?.removeProvider(providerID, assistantID: id)
    }
    func chatGPTSignInURL(assistantID id: String) -> URL {
        active(id)?.chatGPTSignInURL(assistantID: id) ?? URL(string: "about:blank")!
    }

    /// Keep the originating completion, never a global latest callback.
    /// No request, key or browser return address is retained here.
    private func checkedProvider(_ id: String, completion: @escaping (ProviderCheck) -> Void,
                                 start: (AssistantLink, @escaping (ProviderCheck) -> Void) -> Void) {
        let unavailable = ProviderCheck.failed(L("This chat is no longer available."))
        guard let target = capture(id), let link = activeLink(for: target) else {
            completion(unavailable)
            return
        }
        var answered = false
        start(link) { [weak self] result in
            guard !answered else { return }
            answered = true
            completion(self?.activeLink(for: target) == nil ? unavailable : result)
        }
    }

    func addProvider(_ request: ProviderRequest, assistantID id: String, completion: @escaping (ProviderCheck) -> Void) {
        checkedProvider(id, completion: completion) { link, answer in
            link.addProvider(request, assistantID: id, completion: answer)
        }
    }
    func finishChatGPTSignIn(assistantID id: String, completion: @escaping (ProviderCheck) -> Void) {
        checkedProvider(id, completion: completion) { link, answer in
            link.finishChatGPTSignIn(assistantID: id, completion: answer)
        }
    }
}

extension AssistantLinkRouter {
    @MainActor
    func observeEnrollment(firstKeys: Bool = false, using wake: @escaping AutomaticEnrollment.Wake) {
        guard !enrollment.enabled else { return }
        enrollment.start(wake, firstKeys: firstKeys)
        enrollment.update(self, now: now())
    }

    /// The list of what is being removed is a different one now.
    @MainActor
    func removalsChanged() {
        enrollment.update(self, now: now())
    }

    /// Is this computer, or this assistant, being removed on this phone?
    /// While it is, nothing is enrolled from it.
    func isRemoving(_ id: String) -> Bool { removals.contains(id) }

    private func resumeEnrollment() {
        guard enrollment.enabled else { return }
        schedule { [weak self] in
            guard let self else { return }
            self.enrollment.update(self, now: self.now())
        }
    }

    var enrollmentTime: Int64 { now() }
    var enrollmentSuspended: Bool { behind || attempt != nil || pairing != nil }
    var enrollmentReady: Bool { !enrollmentSuspended && catalogKnown }

    @MainActor
    func ready(for request: AutomaticEnrollment.Request) -> Bool {
        guard enrollmentReady else { return false }
        guard mayHold(request.key?.hex) else { return true }
        // A newly opened live host publishes its initial snapshot on the
        // main queue. Allow joining its queue only. After the drain that
        // host must have reported positive state.
        guard request.firstKey, !mayHold(nil),
              request.phase == .resolving || request.phase == .selected,
              let key = request.key, !ambiguousIDs.contains(key.hex),
              let endpoint = destination(key) as? AssistantEnrollmentEndpoint,
              endpoint.enrollmentFront?.hasReported == false else { return false }
        return true
    }

    @MainActor
    func canIssueFirstKey(from main: Target) -> Bool {
        guard factory?.enrollmentAssociation != nil, let route = routes[main.assistant],
              let sender = activeLink(for: main), sender.onChange != nil else { return false }
        if let source = sender as? AssistantEnrollmentEndpoint {
            return source.slot == route.source.slot && source.enrollmentFront != nil
        }
        #if canImport(XCTest)
        return (sender as? FirstKeyFixture)?.slot == route.source.slot
        #else
        return false
        #endif
    }
    func isSubmitting(on id: String) -> Bool { submitting[id] != nil }
    /// A question for its list keeps nobody from changing something.
    func isChanging(on id: String) -> Bool { submitting[id]?.contains(false) == true }
    var needsCatalogRecovery: Bool { !catalogKnown || sources.count != order.count }

    func destination(_ key: LinkPublicKey) -> EnrollmentPeer? {
        sources[.additional(key)]?.link as? EnrollmentPeer
    }

    func assistantOperations(for id: String) -> AssistantDesk.Report? {
        guard let target = capture(id), let link = activeLink(for: target),
              let report = link.assistantOperations(for: id) else { return nil }
        if let scope = report.access?.owner.scope {
            guard scope.assistant == id, scope.device == target.pairing,
                  ChatFront.identity(scope) == target.chat else { return nil }
        }
        return report
    }

    @MainActor
    func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access) async -> Bool {
        guard !Task.isCancelled,
              let target = capture(access.assistant), let link = activeLink(for: target),
              assistantOperations(for: access.assistant)?.stands(on: access) == true else { return false }
        // A user operation takes precedence over waiting for a grant. Only
        // the same host's submit/retry needs its operation slot released.
        let id = target.assistant
        let exclusive: Bool
        switch intent {
        case .submit, .retry, .refresh: exclusive = true
        case .hosts: exclusive = false
        }
        var asks = false
        if case .refresh = intent { asks = true }
        if exclusive { submitting[id, default: []].append(asks) }
        defer {
            if exclusive {
                if let index = submitting[id]?.firstIndex(of: asks) { submitting[id]?.remove(at: index) }
                if submitting[id]?.isEmpty == true { submitting[id] = nil }
                enrollment.update(self, now: now())
            }
        }
        if let request = enrollment.current, request.main == target {
            switch intent {
            case .submit, .retry:
                request.intent.cancel()
                await withCheckedContinuation { waitingActions.append($0) }
                guard !Task.isCancelled, capture(access.assistant) == target,
                      assistantOperations(for: access.assistant)?.stands(on: access) == true else { return false }
            case .refresh: request.intent.cancel()
            case .hosts: break
            }
        }
        let admitted = await link.assistantIntent(intent, using: access)
        return admitted && !Task.isCancelled && capture(access.assistant) == target
    }

    /// The slot belongs to the key in the main's authenticated roster or,
    /// for an assistant that has none yet, in the answer to this request.
    /// Never guess it from a name or split an archived chat.
    @MainActor
    func enrollAssistant(_ target: AssistantIdentity, using access: AssistantDesk.Access) async -> Bool {
        guard !Task.isCancelled, let request = enrollment.begin(target, access: access, router: self),
              await runEnrollment(request) else { return false }
        // The new key changed the computer's list. Only another inquiry
        // can supply it, and with it the turn of the next assistant.
        if request.firstKey { _ = await assistantIntent(.refresh, using: access) }
        return true
    }

    @MainActor
    private func runEnrollment(_ request: AutomaticEnrollment.Request) async -> Bool {
        var transferred = false
        defer {
            enrollment.finish(request, transferred: transferred, router: self, now: now())
            let actions = waitingActions
            waitingActions = []
            for action in actions { action.resume() }
            removals.advance(self)
            if let attempt, let start = attempt.afterEnrollment {
                attempt.afterEnrollment = nil
                schedulePairing(attempt, start)
            }
        }
        guard let factory, let sender = activeLink(for: request.main) as? EnrollmentPeer else { return false }
        if request.firstKey {
            transferred = await issueFirstKey(request, sender: sender)
            // False may include a host-side giveUp. Never adopt whatever
            // device happens to be visible after a failed resolution.
            guard transferred, request.phase == .redeeming, enrollment.valid(request, router: self) else {
                request.intent.cancel()
                return false
            }
            return true
        }
        guard let key = request.key, let receiver = await prepareDestination(request, factory: factory),
              activeLink(for: request.main) === sender, enrollment.valid(request, router: self) else { return false }
        let handed = await sender.transfer(request.target, using: request.access, to: receiver, intent: request.intent)
        transferred = handed || receiver.pendingEnrollmentDevice != nil
        guard destination(key) === receiver, enrollment.valid(request, router: self) else {
            request.intent.cancel()
            return false
        }
        return handed
    }

    @MainActor
    private func prepareDestination(_ request: AutomaticEnrollment.Request, factory: Factory) async -> EnrollmentPeer? {
        guard let key = request.key else { return nil }
        let slot = LinkSlot.additional(key)
        var expected = order
        do {
            guard try factory.slots() == expected, order == expected else { throw LinkSlotFactory.Failure.invalidCatalog }
            guard enrollment.valid(request, router: self) else { return nil }
            let existing: LinkSlot?
            do { existing = try (factory.enrollmentAssociation ?? factory.association)(key) }
            catch { return nil } // A single blocked identity need not invalidate other computers.
            guard existing == nil || existing == slot, order.contains(slot) == (existing == slot),
                  routes[key.hex]?.target == nil, enrollment.valid(request, router: self) else { return nil }
            if request.firstKey {
                guard try factory.slots() == expected, order == expected else { throw LinkSlotFactory.Failure.invalidCatalog }
                guard enrollment.valid(request, router: self) else { return nil }
            }
            if existing == nil {
                guard try factory.reserve(key) == slot else { throw LinkSlotFactory.Failure.inconsistentSlot }
                guard enrollment.valid(request, router: self), order == expected, !order.contains(slot) else {
                    // A cancelled reservation can be recovered as an empty slot.
                    throw LinkSlotFactory.Failure.invalidCatalog
                }
                expected.append(slot)
                if request.firstKey {
                    if try factory.slots() != expected { throw LinkSlotFactory.Failure.invalidCatalog }
                    guard try factory.enrollmentAssociation?(key) == slot,
                          enrollment.valid(request, router: self), routes[key.hex] == nil else {
                        throw LinkSlotFactory.Failure.inconsistentSlot
                    }
                }
                order.append(slot)
                _ = try open(slot)
                changed()
            }
            guard try factory.slots() == expected, order == expected else { throw LinkSlotFactory.Failure.invalidCatalog }
        } catch {
            catalogKnown = false
            changed()
            return nil
        }
        guard let receiver = destination(key), routes[key.hex]?.target == nil, enrollment.valid(request, router: self),
              vacant(receiver, request: request) else { return nil }
        return receiver
    }

    @MainActor
    private func vacant(_ peer: EnrollmentPeer, request: AutomaticEnrollment.Request) -> Bool {
        guard peer.pairing == nil, peer.pairingRemoved == nil, peer.pendingEnrollmentDevice == nil else { return false }
        // A chat kept from an earlier connection goes on in its own place.
        if !request.firstKey { return peer.enrollmentVacant && peer.assistants.allSatisfy(\.state.isDisconnected) }
        guard peer.assistants.isEmpty else { return false }
        if let front = (peer as? AssistantEnrollmentEndpoint)?.enrollmentFront {
            if !front.hasReported { return ready(for: request) }
            let state = front.snapshot
            guard state.device == nil, state.assistant == nil, state.unanswered == 0,
                  state.scope == nil, !state.indeterminate else { return false }
        }
        return peer.stateKnown && peer.enrollmentVacant && !peer.enrollmentLive
    }

    @MainActor
    struct FirstKeyRoute {
        let peer: EnrollmentPeer
        let isCurrent: @MainActor () -> Bool
    }

    @MainActor
    private func issueFirstKey(_ request: AutomaticEnrollment.Request, sender: EnrollmentPeer) async -> Bool {
        guard canIssueFirstKey(from: request.main), enrollment.valid(request, router: self) else { return false }
        let original = order
        if let source = sender as? AssistantEnrollmentEndpoint, let front = source.enrollmentFront {
            let slot = source.slot
            request.checkSelection = { source.slot == slot && source.enrollmentFront === front }
            return await front.enrollFirstKey(request.target, using: request.access, intent: request.intent) { result in
                guard let route = await self.firstKeyRoute(result, request: request, original: original),
                      let endpoint = route.peer as? AssistantEnrollmentEndpoint,
                      let extra = endpoint.enrollmentFront, extra !== front, extra.host !== front.host else { return nil }
                return ChatFront.FirstKeyDestination(front: extra, isCurrent: route.isCurrent)
            }
        }
        #if canImport(XCTest)
        if let fixture = sender as? FirstKeyFixture, !(sender is AssistantEnrollmentEndpoint) {
            return await fixture.issue(request.target, using: request.access, intent: request.intent) { result in
                guard let route = await self.firstKeyRoute(result, request: request, original: original),
                      route.peer is FirstKeyFixture, !(route.peer is AssistantEnrollmentEndpoint) else { return nil }
                return route
            }
        }
        #endif
        return false
    }

    @MainActor
    private func firstKeyRoute(_ result: AssistantOperationResult, request: AutomaticEnrollment.Request,
                               original: [LinkSlot]) async -> FirstKeyRoute? {
        guard let factory, let key = result.target.key, order == original,
              enrollment.resolve(result, for: request, router: self),
              let peer = await prepareDestination(request, factory: factory) else { return nil }
        let slot = LinkSlot.additional(key)
        let expected = original.contains(slot) ? original : original + [slot]
        let sourceCheck = request.checkSelection
        let endpoint = peer as? AssistantEnrollmentEndpoint
        let front = endpoint?.enrollmentFront
        if let endpoint {
            guard endpoint.slot == slot, front != nil else { return nil }
        } else {
            #if canImport(XCTest)
            guard (peer as? FirstKeyFixture)?.slot == slot else { return nil }
            #else
            return nil
            #endif
        }
        request.phase = .selected
        request.checkSelection = { [weak self, weak request] in
            guard let self, let request, sourceCheck?() != false, self.order == expected,
                  self.destination(key) === peer, peer.onChange != nil,
                  endpoint?.enrollmentFront === front, endpoint == nil || endpoint?.slot == slot else { return false }
            if request.phase == .redeeming {
                // Only this exclusive, previously vacant destination can
                // publish the device. Never follow a subsequent replacement.
                if let device = peer.pendingEnrollmentDevice ?? capture(key.hex)?.pairing {
                    guard request.device == nil || request.device == device,
                          peer.pairingRemoved == nil, peer.assistants.allSatisfy({ $0.id == key.hex && !$0.state.isDisconnected })
                    else { return false }
                    request.device = device
                    return true
                }
                if request.device != nil { return false }
            }
            return routes[key.hex] == nil && vacant(peer, request: request)
        }
        guard checkFirstKey(request, expected: expected) else { return nil }
        return FirstKeyRoute(peer: peer) { [weak self, weak request] in
            guard let self, let request, self.checkFirstKey(request, expected: expected) else { return false }
            switch request.phase {
            case .resolving: return false
            case .selected: request.phase = .draining
            case .draining:
                // Last router check. PhoneHost independently verifies
                // durable vacancy at redemption on the destination actor.
                request.phase = .redeeming
            case .redeeming: break
            }
            return true
        }
    }

    @MainActor
    private func checkFirstKey(_ request: AutomaticEnrollment.Request, expected: [LinkSlot]) -> Bool {
        guard let factory, let key = request.key, let association = factory.enrollmentAssociation,
              enrollment.valid(request, router: self) else { return false }
        // After redemption the association reader correctly refuses a
        // non-vacant document. Never use that exception before queue drain.
        if request.phase != .redeeming {
            guard (try? association(key)) == .additional(key), enrollment.valid(request, router: self) else { return false }
        }
        guard (try? factory.slots()) == expected, order == expected else {
            catalogKnown = false
            changed()
            return false
        }
        return enrollment.valid(request, router: self)
    }
}
