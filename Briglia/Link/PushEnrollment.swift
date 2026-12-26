import Foundation

// (Push slice) plan §7.1 steps 1 and 2, the phone's side of the Worker of
// plan §7.2: the app gets Apple's device token, registers it with the
// Worker, receives the Worker's nonce in a background push, confirms it and
// is given a **capability** for that token. The token, the capability and
// the environment are then handed to the host (`PhoneHost.setPushToken`),
// which sends `push_register` to the assistant (`Supervision.swift`).
//
// The Worker's contract (coordinator's brief, 2026-11-29):
// - `POST /register {"token","environment"}` → 202; the Worker then sends a
//   background push `{"aps":{"content-available":1},"briglia":{"nonce":"…"}}`.
// - `POST /confirm {"token","environment","nonce"}` → 200
//   `{"capability":"v1.<day>.<mac>","expires":"<ISO date>"}`; 403: the nonce
//   is not right.
// - (Worker agent's update, 2026-11-29) errors are `{"error":"<code>"}`:
//   `/register` 410 `token_gone` (Apple calls the token dead: the capability
//   is withdrawn, Apple is asked for a token again, registered again later),
//   502 `apple_failed`, 429 (5 a minute per token: the waits below never
//   come near), 413, 415, 500, 503: all asked again after the wait. Exactly
//   the listed keys, `Content-Type: application/json`, at most 2048 bytes.
//   The nonce is 43 characters of base64url.
// - (Codex round 3, note) The Worker's replies are read leniently on purpose,
//   not validated against its exact shapes: registration and error bodies
//   are not read (the status decides); a nonce of 1 to 128 base64url
//   characters is taken (the Worker's are 43); a capability is an opaque
//   printable label of at most 200 bytes; extra fields of a confirmation are
//   ignored; more ISO 8601 spellings than the Worker writes are accepted.
//   The Worker authenticates what matters (the nonce, the capability).
// - (The Worker's CONTRACT.md at `18025de`) `token` is lowercase hex of 64 to
//   200 characters (an Apple token of 32 to 100 bytes; anything else is not
//   sent); duplicate keys are 400 (none are ever sent); 403 at `/confirm`
//   (`bad_nonce`) restarts the registration; 410 asks Apple again; every 5xx
//   (`apple_failed`, `deadline` 502, `not_configured` and
//   `rate_limiter_unavailable` 503, `internal` 500) waits and asks again.
//
// What is never done here: logging a token, a nonce or a capability; asking
// for permission to show notifications (`PushCenter`, the app's); anything
// in a build without a push service (`PushService.from` is nil: the default).

/// The Worker this build talks to: one build-time constant (the build
/// setting `BRIGLIA_PUSH_SERVICE`, written into the Info.plist as
/// `BrigliaPushService`), and Apple's environment of the configuration
/// (`BRIGLIA_PUSH_ENVIRONMENT`: `sandbox` in Debug, `production` in Release,
/// as `BrigliaPushEnvironment`). Empty, missing or anything this reading
/// does not accept: no push service at all.
struct PushService: Sendable, Equatable {
    static let addressKey = "BrigliaPushService"
    static let environmentKey = "BrigliaPushEnvironment"

    let address: URL
    /// `sandbox` or `production` (the computer's closed schema).
    let environment: String

    static func from(info: [String: Any]?) -> PushService? {
        guard let info, let address = info[addressKey] as? String, let environment = info[environmentKey] as? String else {
            return nil
        }
        return parse(address: address, environment: environment)
    }

    /// An `https` address with a host, and nothing else in it (no user, no
    /// query, no fragment); an environment of the two Apple has. Anything
    /// else: nil, never a guess.
    static func parse(address: String, environment: String) -> PushService? {
        guard environment == "sandbox" || environment == "production" else { return nil }
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let components = URLComponents(string: text),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              let url = components.url else { return nil }
        return PushService(address: url, environment: environment)
    }

    func endpoint(_ name: String) -> URL { address.appendingPathComponent(name) }
}

/// What the Worker answered.
enum PushWorkerAnswer: Sendable, Equatable {
    /// `/register` took it (202): the nonce comes in a background push.
    case accepted
    /// `/confirm` gave a capability (200 with a body this reading accepts).
    case enrolled(capability: String, expires: Date)
    /// `/confirm` refused the nonce (403).
    case badNonce
    /// Apple called the token dead (410 `token_gone`).
    case tokenGone
    /// Another refusal (another 4xx).
    case refused(status: Int)
    /// No answer, a server error, a redirect, or a body that is not the
    /// contract's.
    case unavailable
}

protocol PushWorker: Sendable {
    func register(token: String, environment: String) async -> PushWorkerAnswer
    func confirm(token: String, environment: String, nonce: String) async -> PushWorkerAnswer
}

/// The Worker over HTTPS: JSON bodies, no cookies, no cache, no redirects
/// followed, 20 s per request.
final class URLSessionPushWorker: NSObject, PushWorker, URLSessionTaskDelegate, @unchecked Sendable {
    static let maximumBody = 16 * 1024
    /// The Worker refuses a larger request.
    static let maximumRequest = 2048
    private let service: PushService
    private var session: URLSession!

    init(service: PushService, configuration: URLSessionConfiguration = .ephemeral) {
        self.service = service
        super.init()
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 25
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func register(token: String, environment: String) async -> PushWorkerAnswer {
        guard let (status, _) = await post("register", ["token": token, "environment": environment]) else { return .unavailable }
        if status == 202 { return .accepted }
        if status == 410 { return .tokenGone }
        return Self.otherwise(status)
    }

    func confirm(token: String, environment: String, nonce: String) async -> PushWorkerAnswer {
        guard let (status, body) = await post("confirm", ["token": token, "environment": environment, "nonce": nonce]) else {
            return .unavailable
        }
        if status == 403 { return .badNonce }
        guard status == 200 else { return Self.otherwise(status) }
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let capability = object["capability"] as? String, let expiresText = object["expires"] as? String,
              let expires = PushEnrollment.date(expiresText) else { return .unavailable }
        return .enrolled(capability: capability, expires: expires)
    }

    private static func otherwise(_ status: Int) -> PushWorkerAnswer {
        (400..<500).contains(status) ? .refused(status: status) : .unavailable
    }

    private func post(_ name: String, _ fields: [String: String]) async -> (Int, Data)? {
        var request = URLRequest(url: service.endpoint(name))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let body = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
              body.count <= Self.maximumRequest else { return nil }
        request.httpBody = body
        guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse,
              data.count <= Self.maximumBody else { return nil }
        return (http.statusCode, data)
    }

    /// A redirect is not followed: the 3xx is the answer (unavailable).
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// The capability kept across launches: for which token, Worker and
/// environment, and until when.
///
/// (Codex round 1, R3) Or a **tombstone**: `dead` is true, the token is one
/// the Worker said Apple calls dead (410), its capability is never offered
/// again, and `expires` is the earliest moment the same bytes may be
/// registered again (`strikes` 410s in a row so far).
struct PushEnrollmentRecord: Codable, Sendable, Equatable {
    var service: String
    var environment: String
    var token: String
    var capability: String
    var expires: Date
    var dead: Bool? = nil
    var strikes: Int? = nil
}

protocol PushEnrollmentStore: Sendable {
    func load() -> Stored<PushEnrollmentRecord>
    func save(_ record: PushEnrollmentRecord) throws
}

/// The record as one file (`enrollment.json`) in a directory of its own:
/// owner-only, excluded from backups (a restored backup is another phone's
/// token), written whole or not at all.
struct FilePushEnrollmentStore: PushEnrollmentStore {
    let directory: URL
    var url: URL { directory.appendingPathComponent("enrollment.json") }

    func load() -> Stored<PushEnrollmentRecord> {
        switch DurableFile.read(url) {
        case .absent: return .absent
        case .unreadable: return .unreadable
        case .value(let bytes):
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            guard let record = try? decoder.decode(PushEnrollmentRecord.self, from: Data(bytes)) else { return .unreadable }
            return .value(record)
        }
    }

    func save(_ record: PushEnrollmentRecord) throws {
        try DurableFile.prepareDirectory(directory)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        try DurableFile.write(Array(try encoder.encode(record)), to: url)
    }
}

/// (Codex rounds 2 and 3, R1) The hand-over of a push address to the host.
/// What the compiler enforces, and no more: its initializer and the member
/// that calls it are both `fileprivate`, so no code outside this file can
/// make one around another closure or call one. The live link makes the one
/// it attaches with `toHost(of:)` or its application's group. Both use
/// `destination` for the only call of the host's `setPushToken`.
/// `PushCenter` only passes it on. It does not authenticate an address, and it does
/// not stop code in this file or in the host from changing one.
struct PushAddressSink: Sendable {
    fileprivate let handToHost: @Sendable (PushToken?) -> Void
    fileprivate let group: PushHosts?

    fileprivate init(group: PushHosts? = nil, _ send: @escaping @Sendable (PushToken?) -> Void) {
        self.group = group
        self.handToHost = send
    }

    /// The standalone link follows its host across pairings, as before.
    static func toHost(of front: ChatFront) -> Self {
        destination(PushDestination(front, scope: nil))
    }

    private static func destination(_ front: PushDestination) -> Self {
        PushAddressSink { token in front.onHost { host in await host.setPushToken(token) } }
    }

    fileprivate init(hosts: PushHosts) {
        self.init(group: hosts) { Self.distribute($0, to: hosts, newcomersOnly: false) }
    }

    fileprivate func replay(_ token: PushToken?) {
        if let group { Self.distribute(token, to: group, newcomersOnly: true) }
    }

    private static func distribute(_ token: PushToken?, to group: PushHosts, newcomersOnly: Bool) {
        group.visit(newcomersOnly: newcomersOnly) { target in
            // Withdraw even if the host has already changed pairing before
            // the front learns about it. Never cancel a queued withdrawal.
            if token == nil { target.invalidate() }
            let sink = token == nil ? toHost(of: target.front) : destination(target)
            sink.handToHost(token)
        }
    }

    fileprivate func clear(_ front: ChatFront) {
        Self.toHost(of: front).handToHost(nil)
    }
}

/// One place in the front's ordered queue. Only the latest undelivered
/// operation can hold an address. Older queue entries keep just their IDs.
/// Check the host's own pairing in the same actor turn as the handoff.
private final class PushDestination: @unchecked Sendable {
    let front: ChatFront
    let scope: ChatScope?
    private let lock = NSLock()
    private typealias Work = @Sendable (isolated PhoneHost) async -> Void
    private var pending: (id: UUID, work: Work)?

    init(_ front: ChatFront, scope: ChatScope?) {
        self.front = front
        self.scope = scope
    }

    func invalidate() { lock.withLock { pending = nil } }

    func onHost(_ work: @escaping @Sendable (isolated PhoneHost) async -> Void) {
        let id = UUID()
        lock.withLock { pending = (id, work) }
        front.onHost { [self] host in await deliver(id, on: host) }
    }

    private func deliver(_ id: UUID, on host: isolated PhoneHost) async {
        let matches: Bool
        if let scope {
            let current = host.snapshot()
            matches = current.phase == .paired && current.scope == scope && !current.indeterminate
                && current.device == scope.device && current.assistant == scope.assistant
        } else {
            matches = true
        }
        let work = lock.withLock { () -> Work? in
            guard pending?.id == id else { return nil }
            defer { pending = nil }
            return matches ? pending?.work : nil
        }
        if let work { await work(host) }
    }
}

/// One application's live fronts. Membership can change on the main actor
/// while enrollment is suspended. No address is kept for replay here.
/// The lock orders removal, publication and first delivery. It is never
/// held across an await or while running any host operation.
final class PushHosts: @unchecked Sendable {
    private let lock = NSLock()
    private var members: [ObjectIdentifier: PushDestination] = [:]
    private var joining: Set<ObjectIdentifier> = []

    var sink: PushAddressSink { .init(hosts: self) }

    /// True asks enrollment to offer its current value on its own actor.
    /// Removal invalidates queued delivery immediately. Clearing the host
    /// goes through the same serial queue, ahead of any later admission.
    @MainActor
    func update(_ front: ChatFront, scope: ChatScope?) -> Bool {
        let id = ObjectIdentifier(front.host)
        return lock.withLock {
            if let previous = members[id] {
                guard previous.front === front, previous.scope != scope else { return false }
                previous.invalidate()
                members[id] = nil
                joining.remove(id)
                // A wipe changes the queue's scope, not the registration
                // for this pairing. Keep its exact request and retry state.
                if scope == nil || previous.scope?.device != scope?.device || previous.scope?.assistant != scope?.assistant {
                    sink.clear(front)
                }
            }
            guard let scope else { return false }
            members[id] = PushDestination(front, scope: scope)
            joining.insert(id)
            return true
        }
    }

    fileprivate func visit(newcomersOnly: Bool, _ send: (PushDestination) -> Void) {
        lock.withLock {
            if newcomersOnly {
                for id in joining {
                    if let member = members[id] { send(member) }
                }
            } else {
                for member in members.values { send(member) }
            }
            joining.removeAll()
        }
    }
}

/// The registration with the Worker, for this phone's token of this moment.
///
/// Its states: no token yet; `idle` (a token, nothing asked); `registering`
/// (`/register` under way); `awaitingNonce` (the Worker took it; its push has
/// not come, for at most `nonceWait`); `confirming`; `enrolled` (a capability
/// for this token is held); `waiting` (something failed: asked again after
/// `retrySeconds`, one step per failure in a row, the last for ever after);
/// `awaitingAppleToken` (Codex round 1, R3: the Worker said Apple calls the
/// token dead; nothing until Apple's callback, the same bytes again only
/// after `deadRetrySeconds`).
///
/// What it hands on (`publish`, only when it changes): the push address of a
/// capability that is for this token, this Worker and this environment, and
/// has not expired; nil when there is none (a new token, an expiry). A
/// capability is renewed while it is still offered, when less than
/// `renewBefore` is left. A nonce is taken only while one is awaited (a push
/// replayed later, or one that was not asked for, is ignored). Whatever
/// comes back after the token changed is dropped (`generation`).
actor PushEnrollment {
    static let renewBefore: TimeInterval = 10 * 86_400
    static let nonceWait: TimeInterval = 120
    static let retrySeconds: [TimeInterval] = [60, 300, 1_800, 7_200]
    /// (Codex round 1, R3; coordinator) the same bytes Apple gives again after
    /// a 410 are registered again only after these waits, one per 410 in a
    /// row, the last for ever after: a token that stays dead costs at most
    /// about one call a day.
    static let deadRetrySeconds: [TimeInterval] = [3_600, 21_600, 86_400]
    /// The computer's schema: a capability of at most 200 characters.
    static let maximumCapability = 200
    /// The Worker's nonce is 43 characters of base64url; up to this many
    /// of that alphabet are taken (nothing else is sent back to it).
    static let maximumNonce = 128

    enum Phase: Sendable, Equatable {
        case noToken
        case idle
        case registering
        case awaitingNonce(since: Date)
        case confirming
        case enrolled
        case waiting(until: Date)
        /// (Codex round 1, R3) the Worker said Apple calls this token dead:
        /// nothing is registered until Apple's callback gives a token again.
        case awaitingAppleToken
    }

    private let service: PushService
    private let worker: any PushWorker
    private let store: any PushEnrollmentStore
    private let now: @Sendable () -> Date
    private let publish: @Sendable (PushToken?) -> Void
    private let hosts: PushHosts?
    private let tokenGone: @Sendable () -> Void

    private var token: String?
    private var record: PushEnrollmentRecord?
    private var published: PushToken?
    private(set) var phase: Phase = .noToken
    private var failures = 0
    private var generation = 0
    private var lastTokenOrder = 0
    /// (Codex round 1, R2) a nonce that came while `/register` was under way
    /// (the background push can beat the 202): for that generation, at that time.
    private var earlyNonce: (nonce: String, generation: Int, at: Date)?
    /// The store has one record. After retiring two different addresses
    /// in a run, decline all further live record reuse instead of keeping
    /// a growing history of old tokens. Tombstone waits still apply.
    private enum RetiredTokens {
        case none, one(Int), all

        // A process-local hash suffices. A collision can only cause a
        // fresh registration. Never keep the retired device bytes.
        func contains(_ token: String) -> Bool {
            switch self {
            case .none: return false
            case .one(let hash): return hash == token.hashValue
            case .all: return true
            }
        }

        mutating func insert(_ token: String) {
            guard !contains(token) else { return }
            if case .none = self { self = .one(token.hashValue) } else { self = .all }
        }
    }
    private var deadTokens = RetiredTokens.none
    private var strikes = 0
    /// For the tests: how often each thing happened.
    private(set) var counted: [String: Int] = [:]

    init(service: PushService, worker: any PushWorker, store: any PushEnrollmentStore,
         now: @escaping @Sendable () -> Date, publish: @escaping @Sendable (PushToken?) -> Void,
         tokenGone: @escaping @Sendable () -> Void = {}) {
        self.service = service
        self.worker = worker
        self.store = store
        self.now = now
        self.publish = publish
        self.hosts = nil
        self.tokenGone = tokenGone
    }

    /// The app's: the push address goes only to the live link's sink.
    init(service: PushService, worker: any PushWorker, store: any PushEnrollmentStore,
         now: @escaping @Sendable () -> Date, sink: PushAddressSink, tokenGone: @escaping @Sendable () -> Void = {}) {
        self.service = service
        self.worker = worker
        self.store = store
        self.now = now
        self.publish = sink.handToHost
        self.hosts = sink.group
        self.tokenGone = tokenGone
    }

    /// A delayed join request carries no snapshot, address or recipient.
    /// A concurrent announcement already included all then-current joins.
    func refreshHosts() {
        guard let hosts else { return }
        hosts.sink.replay(offered)
    }

    /// The push address handed on last (nil: none). (Codex round 1, R4) An
    /// expired one is withdrawn first, also without a tick.
    var offered: PushToken? {
        withdrawIfExpired(now())
        return published
    }

    /// (Codex round 1, R3) the app should ask Apple for its token (none yet,
    /// or the Worker said the last one is dead).
    var wantsAppleToken: Bool { token == nil || phase == .awaitingAppleToken }

    /// Apple's token, as it comes at every launch (and when it changes).
    func tokenArrived(_ deviceToken: Data, order: Int? = nil) async {
        // Delegate callbacks are ordered on main, their tasks may arrive
        // here out of order. Never let a delayed callback rotate us back.
        if let order {
            guard order > lastTokenOrder else { return }
            lastTokenOrder = order
        }
        guard let hex = Self.hex(deviceToken) else {
            counted["badToken", default: 0] += 1
            return
        }
        if hex == token {
            if phase == .awaitingAppleToken {
                // (Codex round 1, R3) Apple gave the same bytes again: they
                // are registered again, but only after the growing wait.
                counted["sameDeadToken", default: 0] += 1
                phase = .waiting(until: now().addingTimeInterval(Self.deadWait(strikes)))
            }
            await tick()
            return
        }
        if let record { deadTokens.insert(record.token) }
        token = hex
        generation += 1
        failures = 0
        strikes = 0
        earlyNonce = nil
        record = nil
        let loaded = store.load()
        // A capability kept from an earlier launch, for this very token,
        // Worker and environment, not expired, not dead, of the computer's
        // syntax: offered at once.
        if case .value(let stored) = loaded, stored.dead != true, !deadTokens.contains(hex), stored.token == hex,
           stored.environment == service.environment,
           stored.service == service.address.absoluteString, stored.expires > now(),
           Self.acceptable(stored.capability, maximum: Self.maximumCapability) {
            record = stored
            counted["reused", default: 0] += 1
        }
        phase = record == nil ? .idle : .enrolled
        // (Codex round 1, R3) the same bytes the Worker called dead before
        // this start: registered again only after the tombstone's wait.
        // (Codex round 2, note) scoped like a record: same Worker and
        // environment. The wait saved runs from the 410; the wait in a run
        // from Apple's same-bytes callback (a restart after a late callback
        // can shorten what is left of the latter, never past the saved one).
        if case .value(let stored) = loaded, stored.dead == true, stored.token == hex,
           stored.service == service.address.absoluteString, stored.environment == service.environment {
            strikes = max(stored.strikes ?? 1, 1)
            phase = .waiting(until: stored.expires)
            counted["deadAtStart", default: 0] += 1
        }
        announce()
        await tick()
    }

    /// Time passed (the app's minute timer, a return to the front, a token).
    func tick() async {
        guard let token else { return }
        let at = now()
        withdrawIfExpired(at)
        switch phase {
        case .noToken, .registering, .confirming, .awaitingAppleToken:
            return
        case .awaitingNonce(let since):
            if at.timeIntervalSince(since) >= Self.nonceWait {
                counted["nonceTimeout", default: 0] += 1
                retryLater(at)
            }
            return
        case .waiting(let until):
            guard at >= until else { return }
        case .enrolled:
            if let held = record, held.expires.timeIntervalSince(at) >= Self.renewBefore { return }
        case .idle:
            break
        }
        await register(token)
    }

    /// The Worker's nonce, from a background push. True: it gave this
    /// phone a capability.
    @discardableResult
    func nonceArrived(_ nonce: String, tokenOrder: Int? = nil) async -> Bool {
        if let tokenOrder, tokenOrder != lastTokenOrder { return false }
        guard Self.base64url(nonce, maximum: Self.maximumNonce) else {
            counted["nonceIgnored", default: 0] += 1
            return false
        }
        // (Codex round 1, R2) the push came before the 202: kept for the
        // registration under way, used when it answers 202.
        if phase == .registering, earlyNonce == nil {
            earlyNonce = (nonce, generation, now())
            counted["nonceEarly", default: 0] += 1
            return false
        }
        guard case .awaitingNonce(let since) = phase, token != nil else {
            counted["nonceIgnored", default: 0] += 1
            return false
        }
        // (Codex round 1, R2) the deadline, whether or not a tick ran.
        if now().timeIntervalSince(since) >= Self.nonceWait {
            counted["nonceTimeout", default: 0] += 1
            retryLater(now())
            return false
        }
        return await confirm(nonce)
    }

    private func confirm(_ nonce: String) async -> Bool {
        guard let token else { return false }
        let mine = generation
        phase = .confirming
        counted["confirm", default: 0] += 1
        let answer = await worker.confirm(token: token, environment: service.environment, nonce: nonce)
        guard mine == generation else { return false }
        let at = now()
        withdrawIfExpired(at)
        switch answer {
        case .enrolled(let capability, let expires)
            where Self.acceptable(capability, maximum: Self.maximumCapability) && expires > at:
            let fresh = PushEnrollmentRecord(service: service.address.absoluteString, environment: service.environment,
                                             token: token, capability: capability, expires: expires)
            record = fresh
            failures = 0
            phase = .enrolled
            do {
                try store.save(fresh)
            } catch {
                // Offered for this run all the same; the next launch registers again.
                counted["saveFailed", default: 0] += 1
            }
            announce()
            return true
        case .badNonce:
            counted["badNonce", default: 0] += 1
            retryLater(at)
        default:
            counted["confirmFailed", default: 0] += 1
            retryLater(at)
        }
        return false
    }

    private func register(_ token: String) async {
        let mine = generation
        phase = .registering
        counted["register", default: 0] += 1
        let answer = await worker.register(token: token, environment: service.environment)
        guard mine == generation else { return }
        let early = earlyNonce
        earlyNonce = nil
        withdrawIfExpired(now())
        if answer == .accepted {
            strikes = 0
            phase = .awaitingNonce(since: now())
            // (Codex round 1, R2) the nonce that came before this 202, for
            // this generation and within the wait: confirmed now.
            if let early, early.generation == mine, now().timeIntervalSince(early.at) < Self.nonceWait {
                counted["earlyConfirmed", default: 0] += 1
                _ = await confirm(early.nonce)
            }
        } else if answer == .tokenGone {
            // Apple's pings to it would fail: withdrawn at once (the computer
            // keeps its registration until a new one replaces it, and its
            // pings to a dead token do nothing). (Codex round 1, R3) The
            // capability is made unusable on disk too (a tombstone), nothing
            // is registered until Apple's callback, and Apple is asked again.
            counted["tokenGone", default: 0] += 1
            record = nil
            announce()
            strikes += 1
            deadTokens.insert(token)
            let tombstone = PushEnrollmentRecord(service: service.address.absoluteString, environment: service.environment,
                                                 token: token, capability: "", expires: now().addingTimeInterval(Self.deadWait(strikes)),
                                                 dead: true, strikes: strikes)
            do {
                try store.save(tombstone)
            } catch {
                counted["tombstoneFailed", default: 0] += 1
            }
            phase = .awaitingAppleToken
            tokenGone()
        } else {
            counted["registerFailed", default: 0] += 1
            retryLater(now())
        }
    }

    /// The wait before the same dead bytes are registered again, after
    /// `strikes` 410s in a row.
    static func deadWait(_ strikes: Int) -> TimeInterval {
        let steps = deadRetrySeconds
        return steps[min(max(strikes, 1), steps.count) - 1]
    }

    /// (Codex round 1, R4) a capability past its end is withdrawn: at every
    /// tick, after every awaited answer, and when the offer is read.
    private func withdrawIfExpired(_ at: Date) {
        guard let held = record, held.expires <= at else { return }
        deadTokens.insert(held.token)
        record = nil
        counted["expired", default: 0] += 1
        announce()
    }

    private func retryLater(_ at: Date) {
        let steps = Self.retrySeconds
        phase = .waiting(until: at.addingTimeInterval(steps[min(failures, steps.count - 1)]))
        failures += 1
    }

    private func announce() {
        let next = record.map { PushToken(token: $0.token, capability: $0.capability, environment: $0.environment, expires: $0.expires) }
        guard next != published else { return }
        published = next
        counted["published", default: 0] += 1
        publish(next)
    }

    /// Apple's token as the computer's schema and the Worker have it:
    /// lowercase hex of 64 to 200 characters.
    static func hex(_ data: Data) -> String? {
        guard (32...100).contains(data.count) else { return nil }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    /// Printable ASCII without spaces, 1 to `maximum` characters.
    static func acceptable(_ text: String, maximum: Int) -> Bool {
        let bytes = Array(text.utf8)
        return !bytes.isEmpty && bytes.count <= maximum && bytes.allSatisfy { (0x21...0x7E).contains($0) }
    }

    /// Letters, digits, "-" and "_", 1 to `maximum` characters.
    static func base64url(_ text: String, maximum: Int) -> Bool {
        let bytes = Array(text.utf8)
        return !bytes.isEmpty && bytes.count <= maximum && bytes.allSatisfy {
            (0x30...0x39).contains($0) || (0x41...0x5A).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x2D || $0 == 0x5F
        }
    }

    /// An ISO 8601 date-time (with or without fractions of a second) or a
    /// plain date (midnight UTC).
    static func date(_ text: String) -> Date? {
        let full = ISO8601DateFormatter()
        full.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = full.date(from: text) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: text) { return date }
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        day.timeZone = TimeZone(identifier: "UTC")
        return day.date(from: text)
    }
}
