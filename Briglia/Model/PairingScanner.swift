import BrigliaLink
import CryptoKit
import Foundation
import Observation

/// A closure made before dismissal observes the same door. Reopening also
/// rotates the input ID, so no callback from a previous appearance can enter.
final class PairingDoor {
    private(set) var isOpen = true
    func shut() { isOpen = false }
    func open() { isOpen = true }
}

/// Shared only by the installed router, its app bridge and store. The
/// router asks synchronously. An unused approval dies on return, even if
/// the router refused the request before reaching its consent check.
final class ScannerConsent {
    fileprivate(set) weak var active: PairingScanner?
    private var approval: SHA256.Digest?
    private var handoff: SHA256.Digest?

    fileprivate func submit(_ code: String, from scanner: PairingScanner, to router: AssistantLinkRouter,
                            completion: @escaping (PairingProblem?) -> Void) {
        guard active == nil else { completion(.alreadyPaired); return }
        active = scanner
        approval = SHA256.hash(data: Data(code.utf8))
        defer { approval = nil }
        router.pair(code: code, completion: completion)
    }

    func consume(_ offer: PairingOffer) -> Bool {
        let expected = approval
        approval = nil
        // PairingOffer accepts only a canonical payload. Compare every
        // byte, including the secret, ordered relays and original name.
        guard let expected, let payload = try? offer.payload(),
              SHA256.hash(data: Data(payload.utf8)) == expected,
              active?.wantsHandoff == true else { return false }
        handoff = expected
        return true
    }

    /// Only a revocable handle goes on the main queue. Closing the
    /// scanner drops the router's scheduled payload immediately.
    func schedule(_ work: @escaping @MainActor () -> Void, enqueue: (@escaping @MainActor () -> Void) -> Void) {
        guard let active, let id = active.review?.id else { return }
        active.start = work
        enqueue {
            guard active.review?.id == id, let start = active.start else { return }
            active.start = nil
            active.expireIfNeeded()
            guard active.wantsHandoff else {
                if active.asking { active.fail(.withdrawn) }
                return
            }
            start()
        }
    }

    /// The router may wait for a new host's first report. Bind the actual
    /// host ticket once, before ChatFront can queue anything.
    func bind(_ payload: String, ticket: PairingTicket, cancel: @escaping () -> Void) -> Bool {
        let expected = handoff
        handoff = nil
        guard let expected, SHA256.hash(data: Data(payload.utf8)) == expected,
              let active, active.wantsHandoff else { return false }
        active.ticket = ticket
        active.cancelTicket = cancel
        return true
    }

    fileprivate func end(_ scanner: PairingScanner) {
        guard active === scanner else { return }
        active = nil
        approval = nil
        handoff = nil
    }
}

/// One presentation, confined to the interface thread like AppStore.
/// Views capture only input/review IDs. No code in observable state,
/// navigation, timers, errors or completion closures.
@Observable
final class PairingScanner: CustomReflectable {
    var customMirror: Mirror { Mirror(self, children: [:]) }
    struct Review: Equatable {
        let id = UUID()
        let assistant: String
        let name: String
        let expires: Int64
    }

    let door = PairingDoor()
    private(set) var input = UUID()
    private(set) var review: Review?
    private(set) var problem: PairingProblem?
    private(set) var hasText = false
    private(set) var asking = false
    private(set) var ready: AssistantTarget?
    private(set) var deadline: Int64?
    @ObservationIgnored private var code: String?
    /// A code whose computer is still being removed on this phone. The
    /// camera says a code only once: it is read again when that is over.
    @ObservationIgnored private var waiting: (text: String, camera: Bool)?
    @ObservationIgnored fileprivate var start: (@MainActor () -> Void)?
    @ObservationIgnored var clearField: (() -> Void)?
    @ObservationIgnored private weak var store: AppStore?
    @ObservationIgnored private var isCurrent: () -> Bool = { false }
    private let now: () -> Int64
    private var intent: AppStore.SelectionIntent?
    private var origin: AssistantTarget?
    private var invalid: PairingProblem = .notACode
    private var answered = false
    private var sawWait = false
    private var candidate: AssistantTarget?
    fileprivate var ticket: PairingTicket?
    fileprivate var cancelTicket: (() -> Void)?

    init(now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970) }) {
        self.now = now
    }

    func open(_ store: AppStore, isCurrent: @escaping () -> Bool = { true }) {
        if self.store != nil { close() }
        self.store = store
        self.isCurrent = isCurrent
        door.open()
    }

    func close() {
        door.shut()
        isCurrent = { false }
        withdraw()
        store = nil
    }

    static func displayName(_ name: String) -> String {
        var line = ""
        for scalar in name.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator,
                 .privateUse, .unassigned, .surrogate:
                if !line.isEmpty && !line.hasSuffix(" ") { line.append(" ") }
            default:
                if !scalar.properties.isDefaultIgnorableCodePoint { line.unicodeScalars.append(scalar) }
            }
        }
        return line.trimmingCharacters(in: .whitespaces)
    }

    /// Typed edits invalidate the displayed button immediately. A camera
    /// frame cannot replace a review while the user is reading it.
    func read(_ text: String, input source: UUID, camera: Bool) {
        guard door.isOpen, isCurrent(), source == input, !asking, !camera || review == nil else { return }
        let first = waiting == nil
        waiting = nil
        code = nil
        review = nil
        problem = nil
        let payload = text.trimmingCharacters(in: .whitespacesAndNewlines)
        hasText = !camera && !payload.isEmpty
        deadline = hasText ? now() + PairingOffer.lifetimeSeconds : nil
        invalid = .notACode
        if payload.utf8.count <= PairingOffer.maximumPayloadBytes, let offer = try? PairingOffer(payload: payload) {
            if offer.expiresAt <= now() {
                invalid = .expired
            } else if let router = store?.scannerRouter,
                      first ? router.isRemoving(offer.assistant.hex) : router.removals.isAtWork(on: offer.assistant.hex, router) {
                invalid = .removing
                problem = .removing
                waiting = (payload, camera)
                deadline = min(offer.expiresAt, now() + PairingOffer.lifetimeSeconds)
                // The scan is one more reason to try to finish it now.
                if first {
                    Task { @MainActor in
                        router.removals.retry(router)
                        self.checkReview()
                    }
                }
                return
            } else if store?.pairing != nil || store?.scannerRouter?.capture(offer.assistant.hex) != nil {
                invalid = .alreadyPaired
            } else if offer.relays.allSatisfy({ RelayAddress($0).map { RelayDialRule.admits($0) } == true }) {
                code = payload
                origin = store?.target
                intent = store?.selection
                deadline = min(offer.expiresAt, now() + PairingOffer.lifetimeSeconds)
                review = Review(assistant: offer.assistant.hex, name: Self.displayName(offer.name), expires: offer.expiresAt)
                return
            } else {
                invalid = .relay
            }
        }
        if camera {
            problem = invalid
        } else if invalid == .alreadyPaired || invalid == .relay {
            fail(invalid)
        }
    }

    func checkInput(_ source: UUID) {
        guard door.isOpen, input == source, review == nil, !asking, hasText else { return }
        if invalid == .expired { withdraw() }
        problem = invalid
    }

    func expireIfNeeded() {
        if let deadline, now() >= deadline {
            withdraw()
            problem = .expired
        }
    }

    func checkReview() {
        if let waiting {
            read(waiting.text, input: input, camera: waiting.camera)
            return
        }
        guard !asking, let review else { return }
        if store?.pairing != nil || store?.scannerRouter?.capture(review.assistant) != nil { fail(.alreadyPaired) }
    }

    fileprivate var wantsHandoff: Bool {
        door.isOpen && isCurrent() && asking && ticket == nil && !answered && (deadline ?? 0) > now()
            && store?.selection == intent && store?.target == origin && store?.voiceOrigin == nil && store?.isRecording == false
    }

    func connect(_ id: UUID) {
        guard door.isOpen, !asking, let review, review.id == id, let payload = code, let store else { return }
        guard isCurrent() else { close(); return }
        expireIfNeeded()
        guard self.review?.id == id else { return }
        guard let gate = store.scannerConsent, let router = store.scannerRouter,
              store.isLive else { fail(.storage); return }
        guard store.target == origin, store.selection == intent, store.voiceOrigin == nil, !store.isRecording else {
            fail(.withdrawn)
            return
        }
        guard gate.active == nil, store.pairing == nil, router.capture(review.assistant) == nil else {
            fail(.alreadyPaired)
            return
        }

        asking = true
        code = nil
        clearField?()
        clearField = nil
        hasText = false
        intent = store.beginSelection()
        store.dismissPairingRemoved()
        guard door.isOpen, asking, self.review?.id == id, isCurrent() else { close(); return }
        gate.submit(payload, from: self, to: router) { [weak self] refusal in
            guard let self, self.door.isOpen, self.asking, self.review?.id == id, !self.answered else { return }
            self.answered = true
            if let refusal { self.fail(refusal); return }
            guard self.ticket?.device != nil else { self.fail(.withdrawn); return }
            self.reconcile()
        }
    }

    /// Called for every report, including two changes within one UI frame.
    /// Pin the full route if the row beats the host callback. Neither alone
    /// can select a chat or dismiss the scanner.
    func reconcile() {
        guard asking, door.isOpen, let store, let review else { return }
        guard isCurrent() else { close(); return }
        expireIfNeeded()
        guard asking else { return }
        guard store.selection == intent, store.scannerConsent?.active === self else { fail(.withdrawn); return }
        // The first chat can become current automatically. A retained
        // chat can also gain a device key when that same assistant returns.
        // Loss of an unrelated origin is never permission to move focus.
        if let origin, origin.assistant != review.assistant, store.target != origin {
            fail(.withdrawn)
            return
        }
        let row = store.captureChat(review.assistant)
        if let row, row.pairing != nil {
            guard ticket != nil, candidate == nil || candidate == row,
                  ticket?.device == nil || row.pairing == ticket?.device else { fail(.withdrawn); return }
            candidate = row
            if answered { ready = row }
        } else if candidate != nil || (sawWait && store.pairing == nil) {
            if store.pairingRemoved != nil { withdraw() } else { fail(.withdrawn) }
        } else if ticket != nil, store.pairing != nil {
            sawWait = true
        }
    }

    /// Only the visible scanner consumes a successful result. Recheck even
    /// after a SwiftUI update, including the originating navigation intent.
    func finish(_ row: AssistantTarget) -> Bool {
        guard door.isOpen, asking, ready == row, let store, let intent else { return false }
        reconcile()
        guard ready == row, let device = ticket?.device, row.pairing == device,
              ticket?.isRevoked == false, store.captureChat(row.assistant) == row,
              store.target == origin || store.target == row, store.selection == intent,
              store.voiceOrigin == nil, !store.isRecording else {
            if asking { fail(.withdrawn) }
            return false
        }
        cancelTicket = nil
        withdraw()
        guard store.selectChat(row, ifUnchanged: intent), store.target == row else { fail(.withdrawn); return false }
        door.shut()
        return true
    }

    fileprivate func fail(_ reason: PairingProblem) {
        withdraw()
        problem = reason
    }

    func withdraw() {
        let owned = store?.scannerConsent?.active === self
        let pending = owned && asking && !answered
        let cancel = cancelTicket
        store?.scannerConsent?.end(self)
        start = nil
        asking = false
        input = UUID()
        code = nil
        waiting = nil
        clearField?()
        clearField = nil
        hasText = false
        problem = nil
        deadline = nil
        review = nil
        ticket = nil
        cancelTicket = nil
        answered = false
        sawWait = false
        candidate = nil
        ready = nil
        // Until completion the router owns the attempt. After completion
        // its general cancel could affect an unrelated pending enrollment.
        if pending { store?.scannerRouter?.cancelPairing() }
        else if owned { cancel?() }
    }
}

extension AppStore {
    var canOpenScanner: Bool {
        guard isLive, let scannerConsent, let scannerRouter else {
            return AssistantPanel.canScan(isLive: isLive, stateKnown: stateKnown, hasConnection: hasConnection)
        }
        return scannerRouter.canScan && pairing == nil && scannerConsent.active == nil && voiceOrigin == nil && !isRecording
    }

    /// The assistants by computer, as the chat's list shows them.
    var assistantPanel: AssistantPanel {
        AssistantPanel(assistants: assistants, selected: target, computers: pairedComputers)
    }

    /// What the open assistant's computer is called, when it is known.
    var computerName: String {
        if let name = current?.computer, !name.isEmpty { return name }
        return assistantPanel.sections.first { $0.rows.contains(where: \.selected) }?.name ?? ""
    }

    /// Passive projection of authenticated reports for the existing drawer.
    /// A computer that can't be asked just now keeps the names it last sent.
    /// Older peers and independent links continue to have their own rows.
    var pairedComputers: [AssistantPanel.Computer] {
        _ = revision
        guard let router = scannerRouter else { return [] }
        return assistants.compactMap { row in
            guard let main = row.chatTarget, main.pairing != nil, captureChat(row.id) == main,
                  let report = router.assistantOperations(for: row.id)?.displayed else { return nil }
            let current = report.access == nil ? nil : report.directory
            guard let directory = current ?? report.known, directory.computer.hex == row.id else { return nil }
            let members = directory.entries.map { entry -> AssistantPanel.Member in
                let state: AssistantPanel.Member.State
                switch entry.state {
                case .free: state = .ready
                case .working: state = .working
                case .off: state = .off
                case .failed: state = .failed
                case .unknown: state = .unknown
                }
                let identity = entry.identity
                let target = identity.key.flatMap { captureChat($0.hex) }
                return .init(profile: identity.id, generation: identity.generation, name: entry.name,
                             character: entry.character.rawValue, state: state, target: target?.pairing == nil ? nil : target)
            }
            return .init(main: main, name: directory.name, revision: String(directory.revision),
                         reachable: !row.state.isOffline && row.state != .connecting,
                         canCreate: current?.canCreate == true, members: members)
        }
    }
}
