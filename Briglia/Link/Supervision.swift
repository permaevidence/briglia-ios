import BrigliaLink
import Foundation

// The phone's side of the computer's delivery supervision (the CLI's stage
// S11, plan §7.1): what the app tells its assistant so that the computer
// knows when to wake it. Two things travel:
//
// - `presence {state}`: ephemeral, never stored, only inside a reconciled
//   session (`PhoneLink.presence`). The app says `active` when it comes to
//   the front and `background` when it goes behind; it says it again at
//   every new session (the computer keeps it in memory only). `away` is in
//   the computer's rule and is never said by this app: iOS gives no moment
//   to say it.
// - `push_register {id, token, capability, environment}`: numbered (the
//   link keeps it in its file until the computer answers; the computer
//   replaces the phone's earlier registration and answers with a `result`,
//   `ok` or `storage`).
//
// **The push address** (push slice): Apple's device token and the Worker's
// capability for it, from `PushEnrollment` (`PushEnrollment.swift`, plan
// §7.1, §7.2) through `PushCenter` and the live link's `pushSink`, the one
// real path; only in a build whose push service is set (the build setting
// `BRIGLIA_PUSH_SERVICE`, empty by default: then no token at all). Otherwise
// a token exists only where a test or the laboratory sets one
// (`PushToken.laboratory`, in a debug build for the simulator only), and the
// real path is then not attached. What this guarantees about the laboratory
// (Codex round 1, R2): a release build never creates a made-up registration
// (`laboratory` is not in it), and it cannot reach any relay of a laboratory
// pairing (those are loopback `ws://` addresses, which a release build
// refuses to dial: `RelayDialRule.admits`), so a registration a lab
// container may still hold is never sent from it. A simulator container
// never reaches a phone, and the first TestFlight build starts from a clean
// container (the stored-format baseline rule). `tools/release-check.sh`
// holds the source to this: the made-up token only in the debug-and-simulator
// condition (below), a real push address made only
// in `PushEnrollment.swift` and handed to the host only by the live link.

/// The push address the app registers with its assistant, as plan §7.1
/// names it: Apple's device token, the Worker's capability for it, and
/// which of Apple's two environments it belongs to.
struct PushToken: Sendable, Equatable {
    var token: String
    var capability: String
    /// `sandbox` or `production` (the computer's closed schema).
    var environment: String
    /// (Codex round 1, R4) when the capability ends (the Worker's `expires`);
    /// never sent, only for the host to refuse an address that reaches it
    /// late. Nil: none known (the laboratory's).
    var expires: Date? = nil

    #if DEBUG && targetEnvironment(simulator)
    /// A made-up registration for a test or the laboratory: never a real
    /// token, never a real capability. Only in a debug build for the
    /// simulator (Codex round 1, R2), never in a release or device build.
    static func laboratory(_ token: String) -> PushToken {
        PushToken(token: token, capability: "lab-capability", environment: "sandbox")
    }
    #endif
}

/// The registration of this run: whether the pairing of this moment was
/// told the push address of this moment, and what came of it. Memory only:
/// after the app starts again it registers again once (as an app sends its
/// token to its provider at every launch); the computer keeps one
/// registration per phone and replaces it.
struct PushRegistration: Sendable, Equatable {
    enum Phase: Sendable, Equatable {
        /// Nothing asked for this pairing and this address yet.
        case idle
        /// Handed to the link (it keeps it and sends it again); no answer yet.
        case asked(id: String)
        /// Its save reported a failure and the link's file could not be read
        /// back: whether it is on its way is not known. Settled from the file
        /// when it can be read, or by the computer's answer.
        case unsure(id: String)
        /// The computer saved it (`result ok`).
        case registered
        /// The computer refused it with this code, or its answer said it did
        /// not run it: not asked again in this run for this pairing and
        /// address.
        case refused(code: String)
    }

    /// The pairing it is for: the device key of the pairing (a new pairing
    /// has a new key) and the assistant.
    private(set) var pairing: String?
    private(set) var token: PushToken?
    private(set) var phase: Phase = .idle
    private(set) var submittedRoute: PushRoute?
    /// A registration the computer could not save, or one that never left
    /// the phone, is asked again after these waits (one per failure in a
    /// row, the last one for ever after).
    static let retryMilliseconds: [Int64] = [60_000, 300_000, 1_800_000]
    private(set) var failures = 0
    private(set) var notBefore: Int64?

    /// The pairing and the address of this moment. Another pairing, another
    /// address, or none: what was asked before is void (its answer, if it
    /// comes, is no longer taken).
    mutating func follow(pairing next: String?, token nextToken: PushToken?) {
        guard next != pairing || nextToken != token else { return }
        pairing = next
        token = nextToken
        submittedRoute = nil
        phase = .idle
        failures = 0
        notBefore = nil
    }

    /// Whether a route could still go with a registration: one is to be
    /// made, or the one the computer has came without a route.
    var takesRoute: Bool { phase == .idle || (phase == .registered && submittedRoute == nil) }

    /// An upgrade waits for the numbered registration to settle. A new
    /// session must rediscover support, but does not undo a successful
    /// registration. Storage backoff and permanent refusals still stand.
    mutating func upgrade(to route: PushRoute) {
        if phase == .registered, submittedRoute != route { phase = .idle }
    }

    mutating func submitting(_ route: PushRoute?) { submittedRoute = route }

    /// Whether a registration should be handed to the link now.
    func due(now: Int64) -> Bool {
        guard pairing != nil, token != nil, phase == .idle else { return false }
        if let notBefore, now < notBefore { return false }
        return true
    }

    /// The id of the registration being waited for, if any.
    var waitingID: String? {
        switch phase {
        case .asked(let id), .unsure(let id): return id
        default: return nil
        }
    }

    mutating func asked(_ id: String) { phase = .asked(id: id) }
    mutating func unsure(_ id: String) { phase = .unsure(id: id) }

    /// It did not leave the phone (refused before it was saved, or the
    /// link's file proves it is not there): asked again after the wait.
    mutating func notSent(now: Int64) { retryLater(now: now) }

    /// The link's file can be read again: an unsure registration is on its
    /// way when the file holds it, and was not sent when it does not.
    mutating func settleUnsure(waiting itemIDs: Set<String>, now: Int64) {
        guard case .unsure(let id) = phase else { return }
        if itemIDs.contains(where: { LinkText.same($0, id) }) {
            phase = .asked(id: id)
        } else {
            retryLater(now: now)
        }
    }

    /// The computer's `result` for it (a `control` entry of the chat). True:
    /// it was this registration's.
    mutating func took(result message: ControlMessage, now: Int64) -> Bool {
        guard message.type == .result, let id = message.requestID, let waiting = waitingID, LinkText.same(id, waiting) else {
            return false
        }
        let ok = message.flag("ok") ?? false
        let code = message.text("code") ?? ""
        if ok {
            phase = .registered
            failures = 0
            notBefore = nil
        } else if LinkText.same(code, "storage") {
            // The computer could not save it: asked again later.
            retryLater(now: now)
        } else {
            phase = .refused(code: code)
        }
        return true
    }

    /// What the link learned about the item (the computer's answer about
    /// it). True: it was this registration's, and it settled it.
    mutating func took(outcome itemID: String, state word: String, ok: Bool?, code: String?, now: Int64) -> Bool {
        guard let waiting = waitingID, LinkText.same(itemID, waiting) else { return false }
        if LinkText.same(word, "result") {
            if ok == true {
                phase = .registered
                failures = 0
                notBefore = nil
            } else if LinkText.same(code ?? "", "storage") {
                retryLater(now: now)
            } else {
                phase = .refused(code: code ?? "")
            }
        } else if LinkText.same(word, "refused") || LinkText.same(word, "stale") || LinkText.same(word, "conflict") {
            phase = .refused(code: code ?? word.lowercased())
        } else if LinkText.same(word, "uncertain") {
            // The computer started it and does not know how it ended: a
            // registration is safe to repeat (the computer replaces it).
            retryLater(now: now)
        } else {
            // "in_progress", "not_saved", "accepted": the link keeps it and
            // sends it again.
            return false
        }
        return true
    }

    private mutating func retryLater(now: Int64) {
        let steps = Self.retryMilliseconds
        notBefore = now + steps[min(failures, steps.count - 1)]
        failures += 1
        phase = .idle
    }

    /// For the snapshot and the tests: one word.
    var word: String {
        switch phase {
        case .idle: return token == nil ? "none" : "idle"
        case .asked: return "asked"
        case .unsure: return "unsure"
        case .registered: return "registered"
        case .refused(let code): return "refused:" + code
        }
    }
}
