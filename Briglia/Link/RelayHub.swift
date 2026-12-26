import BrigliaLink
import Foundation

/// The phone's connections to the relays of its pairing (plan §4.4, §4.5,
/// §9.3): one socket and one `RelaySession` per relay, the publishes no
/// relay has accepted yet, and the deletion requests for wraps that were
/// dealt with. It is the app's counterpart of the CLI's `RelaySet`, with the
/// same rules, on `URLSessionWebSocketTask` instead of swift-nio.
///
/// **It has no thread and no timer of its own.** Its owner (`PhoneHost`, an
/// actor) calls it for everything: what the user or the link wants
/// transmitted, each event of a socket, and time passing (`tick`). So a
/// connection never does anything "by itself" beside its owner: once
/// `shut` has returned, nothing is dialled, written or handed over, and the
/// owner drops what an old hub's sockets still report (they are closed, and
/// their events carry that hub's number).
///
/// **What it promises.** A stored transmission is wrapped and handed to
/// every connected relay. It counts as published when one relay answered
/// `OK` (the owner is told which transmission: `.published`); until then it
/// is kept as a ticket and made again, each time as a **new wrap of the
/// same rumor** (a relay that already holds a wrap does not deliver it
/// again): after its delay when every relay that had it refused it, when
/// none answered in time, or when the connections that carried it went
/// down; and at once when a relay comes up. An ephemeral transmission is
/// handed over once or not at all.
///
/// **A few at a time.** At most `maximumInFlight` publishes wait for a
/// relay's answer; the others take their turn in the order they asked. And
/// **one wrap is made per turn** (`turn`): the owner gives the hub a turn
/// after everything that was already waiting for the owner, so between two
/// wraps it reads what the relays answered, and an answer is never kept
/// waiting behind a burst of wraps until its timeout has passed. (The
/// CLI's relay set has the same two rules and the same number.)
///
/// **Taking back.** What is withdrawn is withdrawn wherever the hub still
/// holds a copy: the ticket, the wrap each relay was handed for it and has
/// not answered, and the wrap a relay still holds after another relay
/// accepted the same publish (with no ticket left). A frame that was
/// written to a socket cannot be recalled; nothing is written again for
/// what was withdrawn.
///
/// **What it does not promise.** Delivery. Relays lose what they accepted;
/// the link's numbering, acknowledgements and resends make an exchange
/// complete. Everything kept here is memory and is bounded.
final class RelayHub {
    struct Timing: Sendable {
        /// From the dial to the open WebSocket (TLS included).
        var connectTimeout: Int64 = 15_000
        /// A ping every interval; one still unanswered when the next is due
        /// ends the connection.
        var pingInterval: Int64 = 30_000
        /// Reconnection: base, doubled per failure in a row, capped; each
        /// wait is between half and the whole of its step.
        var backoffBase: Int64 = 1_000
        var backoffCap: Int64 = 300_000
        /// A connection that stayed up this long resets the backoff.
        var stableAfter: Int64 = 30_000
        /// A relay that says `rate-limited:` is left alone at least this long.
        var restFor: Int64 = 60_000
        /// How long a relay may take to answer an event it was handed.
        var publishTimeout: Int64 = 10_000
        /// How long a new connection may go without serving the subscription.
        var subscribeTimeout: Int64 = 30_000
        /// Deletion requests are collected this long and leave as one event.
        var deletionDelay: Int64 = 5_000
        /// A publish no relay accepted is made again after these delays,
        /// the last one for ever (plan §4.4: 5 s … 5 min).
        var republishAfter: [Int64] = [5_000, 15_000, 60_000, 300_000]
        /// (Build 5) when the app comes back to the front, a connection that
        /// looks up must answer a ping this soon, or it is dialled again: a
        /// socket the system closed while the app was suspended says nothing
        /// until a write fails or the next keep-alive ping goes unanswered
        /// (up to two ping intervals).
        var probeTimeout: Int64 = 4_000
    }

    enum Event {
        /// A gift wrap a relay delivered. Not verified, not deduplicated:
        /// `LinkIntake` does both.
        case wrap(NostrEvent)
        /// The number of connected relays changed.
        case connectivity(up: Int)
        /// A relay said `OK` to a wrap of this stored transmission.
        case published(Transmission)
    }

    struct RelayStatus: Sendable, Equatable {
        var address: String
        var up: Bool
        var accepted: Int
        var refused: Int
        var connects: Int
        var failures: Int
    }

    static let maximumTickets = 256
    /// Publishes that wait for a relay's answer at the same time.
    static let maximumInFlight = 16
    static let maximumDeletions = 1_000
    static let subscription = "briglia"

    private enum Phase {
        case waiting(until: Int64)
        case connecting(since: Int64)
        case up(since: Int64)
    }

    private struct Line {
        let address: RelayAddress
        var session: RelaySession
        var socket: RelaySocket?
        var serial = 0
        var phase: Phase = .waiting(until: 0)
        var failuresInARow = 0
        var pingAt: Int64 = 0
        var pingOutstanding = false
        var caughtUp = false
        var delivered = 0
        var lookedAt: Int64 = 0
        var deliveredAtLook = 0
        /// Events handed to this relay and not answered yet: when, the
        /// ticket they belong to, if any, and **what they are a wrap of**
        /// (nil for the phone's own deletion requests). A copy outlives
        /// its ticket when another relay said OK first, and the relay's
        /// session transmits it once more after it asked for
        /// authentication: so a copy says by itself whom it is for and
        /// what kind of traffic it is, and every withdrawal can reach it
        /// (`cancel`, `withdraw`).
        var handed: [String: (at: Int64, ticket: String?, transmission: Transmission?)] = [:]
        var silences = 0
        var connects = 0
        var failures = 0
        /// (Build 5) a relay that said `rate-limited:` is not dialled before
        /// this, not even when the app comes back to the front (`wake`).
        var restUntil: Int64 = 0

        var isUp: Bool {
            if case .up = phase { return true }
            return false
        }
    }

    private struct Ticket {
        let transmission: Transmission
        /// How many wraps were made for it.
        var wraps = 0
        /// The wrap each relay has and has not answered.
        var awaiting: [Int: String] = [:]
        /// When it is made again, once no relay has it.
        var nextAt: Int64?
    }

    /// One accepted hello. Only tickets submitted during this session can
    /// qualify a socket, even if an old ticket echoes the same challenge.
    private struct PresenceSession {
        let recipient: LinkPublicKey
        let challenge: String
        let wipe: Int64
        var pending: Set<String> = []
        var connections: [Int: Int] = [:] // line -> socket serial
        var accepted: Transmission?
        var replay: String?
        var said: String?
        var wrapID: String?
    }

    private var presence: PresenceSession?
    private let identity: LinkSecretKey
    private let factory: any RelaySocketFactory
    private let timing: Timing
    private let jitter: () -> Double
    private let sink: @Sendable (Int, Int, SocketEvent) -> Bool
    private var entropy = SystemEntropy()
    private var lines: [Line] = []
    private var tickets: [String: Ticket] = [:]
    private var order: [String] = []
    /// Tickets that want a wrap made now, in the order they asked.
    private var ready: [String] = []
    /// Transmissions a relay accepted, until the owner is told.
    private var accepted: [Transmission] = []
    private var deletions: [String] = []
    private var deletionsAt: Int64?
    private var lastUp = 0
    private var open = false
    /// It was shut: a hub is used once.
    private var ended = false
    private(set) var counters = Counters()

    struct Counters: Sendable, Equatable {
        var published = 0
        var ticketsDropped = 0
        var ticketsReplaced = 0
        var ticketsWithdrawn = 0
        /// Events given up at a relay because what they are a wrap of was
        /// withdrawn (a recipient's traffic, a kind of transmission).
        var handedWithdrawn = 0
        var ephemeralUnsent = 0
        var deletionsRequested = 0
        var unanswered = 0
        /// The most publishes that ever waited for an answer at once.
        var peakInFlight = 0
    }

    /// `sink` is called from the sockets' threads with (relay, connection
    /// number, event); the owner hands each to `socketEvent`, in order.
    /// What it answers to a frame is whether the socket may read on (see
    /// `RelaySocketFactory`); `resumeReading` is the owner's "go on".
    init(
        addresses: [RelayAddress], identity: LinkSecretKey, factory: any RelaySocketFactory, timing: Timing = Timing(),
        jitter: @escaping () -> Double = { Double.random(in: 0.5...1) },
        sink: @escaping @Sendable (Int, Int, SocketEvent) -> Bool
    ) {
        self.identity = identity
        self.factory = factory
        self.timing = timing
        self.jitter = jitter
        self.sink = sink
        let filter = RelayFilter(kinds: [GiftWrap.durableKind, GiftWrap.ephemeralKind], recipients: [identity.publicKey.hex])
        for address in addresses {
            lines.append(Line(
                address: address,
                session: RelaySession(address: address.canonical, subscription: RelayHub.subscription, filter: filter)))
        }
    }

    // MARK: What the owner reads

    var isOpen: Bool { open }
    var upCount: Int { lines.filter { $0.isUp }.count }
    /// Publishes no relay has accepted yet.
    var waiting: Int { tickets.count }
    /// Publishes that wait for a relay's answer.
    var inFlight: Int { tickets.values.filter { !$0.awaiting.isEmpty }.count }
    /// Events handed to relays and not answered or given up yet.
    var handedCount: Int { lines.reduce(0) { $0 + $1.handed.count } }
    /// A wrap could be made now: the owner gives the hub a turn (`turn`)
    /// when it has dealt with what was waiting for it.
    var wantsTurn: Bool {
        open && !ready.isEmpty && inFlight < RelayHub.maximumInFlight && lines.contains { $0.isUp }
    }
    var status: [RelayStatus] {
        lines.map {
            RelayStatus(
                address: $0.address.canonical, up: $0.isUp, accepted: $0.session.health.accepted, refused: $0.session.health.refused,
                connects: $0.connects, failures: $0.failures)
        }
    }

    // MARK: Life

    /// Dials the relays. A hub that was shut is not started again.
    func start(now: LinkTime) {
        guard !open, !ended else { return }
        open = true
        guard !resting else { return }
        for index in lines.indices { dial(index, now: now.milliseconds) }
    }

    // MARK: The app behind and in front (build 5)

    /// Whether the connections are closed for the app's suspension: nothing
    /// is dialled until `wake`.
    private(set) var resting = false

    /// The app's extra time behind is over (`LiveLink`): every connection is
    /// closed now, cleanly, rather than left for the system to cut while the
    /// app is suspended, and none is dialled until `wake`. Not a failure:
    /// no backoff grows. What was handed to a relay and not answered is made
    /// again later (as after any drop). May be called on a hub not started
    /// yet: it then starts resting.
    func rest(now: LinkTime) -> [Event] {
        guard !ended else { return [] }
        endPresenceSession()
        resting = true
        let now = now.milliseconds
        for index in lines.indices {
            if case .waiting = lines[index].phase { continue }
            lines[index].socket?.close()
            lines[index].socket = nil
            lines[index].session.connectionDown()
            lines[index].handed = [:]
            lines[index].phase = .waiting(until: now)
            for key in order {
                guard tickets[key]?.awaiting[index] != nil else { continue }
                tickets[key]?.awaiting[index] = nil
                if tickets[key]?.awaiting.isEmpty == true { reschedule(key, now: now) }
            }
        }
        var events: [Event] = []
        announce(into: &events)
        return events
    }

    /// The app came back to the front: a relay waiting for its next dial is
    /// dialled now (its backoff may have grown while the app was behind; a
    /// rate-limited relay keeps its rest), a dial older than `probeTimeout`
    /// is made again, and a connection that looks up must answer a ping
    /// within `probeTimeout` (`upkeep` ends it otherwise).
    func wake(now: LinkTime) {
        resting = false
        guard open else { return }
        let now = now.milliseconds
        for index in lines.indices {
            switch lines[index].phase {
            case .waiting:
                if now >= lines[index].restUntil { dial(index, now: now) }
            case .connecting(let since):
                guard now - since >= timing.probeTimeout else { continue }
                lines[index].socket?.close()
                lines[index].socket = nil
                lines[index].session.connectionDown()
                dial(index, now: now)
            case .up:
                lines[index].pingOutstanding = true
                lines[index].pingAt = now + timing.probeTimeout
                lines[index].socket?.ping()
            }
        }
    }

    /// Ends the hub. When this returns nothing more is dialled, written or
    /// handed over; whatever waited is gone with it.
    func shut() {
        open = false
        ended = true
        presence = nil
        for index in lines.indices {
            lines[index].socket?.close()
            lines[index].socket = nil
            lines[index].session.connectionDown()
            lines[index].handed = [:]
            lines[index].phase = .waiting(until: Int64.max)
        }
        tickets = [:]
        order = []
        ready = []
        accepted = []
        deletions = []
        deletionsAt = nil
    }

    /// The owner has room again: every connection that stopped reading
    /// reads on.
    func resumeReading() {
        guard open else { return }
        for line in lines { line.socket?.resume() }
    }

    private func dial(_ index: Int, now: Int64) {
        guard open else { return }
        lines[index].serial += 1
        lines[index].phase = .connecting(since: now)
        let serial = lines[index].serial
        let sink = self.sink
        lines[index].socket = factory.open(lines[index].address) { event in sink(index, serial, event) }
    }

    // MARK: The sockets

    /// An event of a socket. One of a connection that is over is dropped.
    func socketEvent(line index: Int, serial: Int, _ event: SocketEvent, now: LinkTime) -> [Event] {
        guard open, lines.indices.contains(index), lines[index].serial == serial else { return [] }
        let now = now.milliseconds
        var events: [Event] = []
        switch event {
        case .opened:
            guard case .connecting = lines[index].phase else { return [] }
            lines[index].phase = .up(since: now)
            lines[index].connects += 1
            lines[index].pingAt = now + timing.pingInterval
            lines[index].pingOutstanding = false
            lines[index].caughtUp = false
            lines[index].delivered = 0
            lines[index].deliveredAtLook = 0
            lines[index].lookedAt = now
            lines[index].silences = 0
            lines[index].handed = [:]
            perform(lines[index].session.connectionUp(), index, now: now, into: &events)
            // Whatever no relay holds takes its turn now, not when its time comes.
            for key in order where tickets[key]?.awaiting.isEmpty == true { attempt(key) }
        case .text(let bytes):
            guard lines[index].isUp else { return [] }
            var entropy = self.entropy
            let outputs = lines[index].session.received(bytes, secret: identity, now: LinkTime(milliseconds: now), entropy: &entropy)
            self.entropy = entropy
            perform(outputs, index, now: now, into: &events)
        case .pong:
            lines[index].pingOutstanding = false
        case .closed:
            down(index, now: now, rest: false)
        }
        events += accepted.map { Event.published($0) }
        accepted = []
        announce(into: &events)
        return events
    }

    private func perform(_ outputs: [RelaySession.Output], _ index: Int, now: Int64, into events: inout [Event]) {
        var rest = false
        var ended = false
        for output in outputs {
            // A connection that was given up inside this very frame says
            // nothing more.
            guard lines[index].isUp else { return }
            switch output {
            case .transmit(let frame):
                lines[index].socket?.send(frame)
            case .event(let event):
                lines[index].delivered += 1
                events.append(.wrap(event))
            case .published(let eventID, let accepted, let reason):
                settle(eventID, accepted: accepted, relay: index, now: now)
                if !accepted, reason == .rateLimited { rest = true }
            case .caughtUp:
                lines[index].caughtUp = true
            case .subscriptionEnded(let reason):
                ended = true
                if reason == .rateLimited { rest = true }
            case .refused:
                break
            }
        }
        if rest || ended { down(index, now: now, rest: rest) }
    }

    /// The connection is over: what it carried is not answered any more,
    /// and the relay is dialled again after its wait.
    private func down(_ index: Int, now: Int64, rest: Bool) {
        guard open else { return }
        if case .waiting = lines[index].phase { return }
        if case .up(let since) = lines[index].phase, now - since >= timing.stableAfter { lines[index].failuresInARow = 0 }
        lines[index].socket?.close()
        lines[index].socket = nil
        lines[index].session.connectionDown()
        lines[index].failures += 1
        lines[index].failuresInARow += 1
        let doublings = min(lines[index].failuresInARow - 1, 20)
        let step = min(timing.backoffCap, timing.backoffBase << Int64(doublings))
        var wait = Int64(Double(step) * min(max(jitter(), 0.5), 1))
        if rest {
            wait = max(wait, timing.restFor)
            lines[index].restUntil = now + timing.restFor
        }
        lines[index].phase = .waiting(until: now + wait)
        lines[index].handed = [:]
        presence?.connections[index] = nil
        if upCount == 0 { endPresenceSession() }
        for key in order {
            guard tickets[key]?.awaiting[index] != nil else { continue }
            tickets[key]?.awaiting[index] = nil
            // No relay has it any more: it is made again after its delay
            // (or at once when a relay comes up), like a publish that was
            // refused or not answered.
            if tickets[key]?.awaiting.isEmpty == true { reschedule(key, now: now) }
        }
    }

    private func announce(into events: inout [Event]) {
        let up = upCount
        guard up != lastUp else { return }
        lastUp = up
        events.append(.connectivity(up: up))
    }

    // MARK: Time

    /// `readingPaused`: the owner has stopped reading from the relays
    /// until it has taken what waits (`ReadingGate`). What a relay sent
    /// meanwhile is in its socket, unread, so a subscription that looks
    /// silent then is not judged (`upkeep`).
    func tick(now: LinkTime, readingPaused: Bool = false) -> [Event] {
        guard open else { return [] }
        let now = now.milliseconds
        var events: [Event] = []
        for index in lines.indices {
            switch lines[index].phase {
            case .waiting(let until):
                if until <= now, !resting { dial(index, now: now) }
            case .connecting(let since):
                if now - since >= timing.connectTimeout { down(index, now: now, rest: false) }
            case .up:
                upkeep(index, now: now, readingPaused: readingPaused)
            }
        }
        for key in order {
            guard let ticket = tickets[key], ticket.awaiting.isEmpty else { continue }
            if let nextAt = ticket.nextAt, nextAt > now { continue }
            attempt(key)
        }
        if let deletionsAt, deletionsAt <= now { flushDeletions(now: now) }
        announce(into: &events)
        return events
    }

    /// A connection that is up: its keep-alive, its subscription, and the
    /// events it was handed and has not answered.
    private func upkeep(_ index: Int, now: Int64, readingPaused: Bool) {
        if lines[index].pingAt <= now {
            if lines[index].pingOutstanding {
                down(index, now: now, rest: false)
                return
            }
            lines[index].pingOutstanding = true
            lines[index].pingAt = now + timing.pingInterval
            lines[index].socket?.ping()
        }
        // A connection whose subscription is not served delivers nothing
        // and looks alive. Until the relay has said "that was everything
        // stored", it is looked at every `subscribeTimeout`, and given up
        // if not one event came since the last look. Not while reading is
        // stopped for a slow owner: what this relay delivered, its "that
        // was everything" included, may be waiting in the socket behind
        // another relay's frames. It is looked at again a whole timeout
        // later, against the same count (the CLI's relay set does the same).
        if !lines[index].caughtUp, now - lines[index].lookedAt >= timing.subscribeTimeout {
            if readingPaused {
                lines[index].lookedAt = now
            } else if lines[index].delivered == lines[index].deliveredAtLook {
                down(index, now: now, rest: false)
                return
            } else {
                lines[index].lookedAt = now
                lines[index].deliveredAtLook = lines[index].delivered
            }
        }
        // Every event handed to a relay has a bounded life there.
        let late = lines[index].handed.filter { now - $0.value.at >= timing.publishTimeout }
        for (eventID, entry) in late {
            lines[index].handed[eventID] = nil
            lines[index].session.abandon(eventID)
            lines[index].silences += 1
            counters.unanswered += 1
            if let key = entry.ticket, tickets[key]?.awaiting[index] == eventID {
                tickets[key]?.awaiting[index] = nil
                if tickets[key]?.awaiting.isEmpty == true { reschedule(key, now: now) }
            }
        }
        if lines[index].silences >= 3 { down(index, now: now, rest: false) }
    }

    // MARK: Publishes

    private static func key(of transmission: Transmission) -> String {
        transmission.rumor.id + ":" + transmission.recipient.hex
    }

    private func wrapped(_ transmission: Transmission, now: Int64) -> NostrEvent? {
        var entropy = self.entropy
        defer { self.entropy = entropy }
        return try? GiftWrap.wrap(
            transmission.rumor, author: identity, recipient: transmission.recipient, delivery: transmission.delivery,
            now: now / 1000, entropy: &entropy)
    }

    /// Hands an event to one relay. False: its session did not take it.
    private func hand(_ event: NostrEvent, to index: Int, ticket: String?, transmission: Transmission?, now: Int64) -> Bool {
        guard open, lines[index].isUp, let socket = lines[index].socket else { return false }
        let outputs = lines[index].session.publish(event)
        var sent = false
        for case .transmit(let frame) in outputs {
            socket.send(frame)
            sent = true
        }
        guard sent else { return false }
        lines[index].handed[event.id] = (at: now, ticket: ticket, transmission: transmission)
        return true
    }

    // MARK: Presence

    var presenceSaid: String? { presence?.said }

    func beginPresenceSession(recipient: LinkPublicKey, challenge: String, wipe: Int64) {
        endPresenceSession()
        guard open, upCount > 0 else { return }
        presence = PresenceSession(recipient: recipient, challenge: challenge, wipe: wipe)
    }

    func endPresenceSession() {
        abandonPresence()
        // Only a handoff requested here for a late relay belongs to
        // presence. The link's own publishes keep their usual lifetime.
        if let key = presence?.replay { retire(key) }
        presence = nil
    }

    /// A relay may still be holding the previous state for an auth retry.
    private func abandonPresence() {
        guard let id = presence?.wrapID else { return }
        for index in lines.indices where lines[index].handed[id] != nil {
            lines[index].handed[id] = nil
            lines[index].session.abandon(id)
        }
        presence?.wrapID = nil
    }

    private func handedReconciliation(to index: Int) -> Bool {
        lines[index].isUp && presence?.connections[index] == lines[index].serial
    }

    /// Called from upkeep, including immediately after each durable turn.
    /// Keep only the desired state in the host until a socket can take it.
    func preparePresence(_ state: String, now: LinkTime) -> Bool {
        guard open, let session = presence, session.said != state else { return false }
        abandonPresence()
        if !session.connections.isEmpty {
            return lines.indices.contains { handedReconciliation(to: $0) && lines[$0].session.kept < RelaySession.maximumAwaiting }
        }
        // A late relay may be all that's left of a still-live session.
        // If publication already ended the ticket, give that same durable
        // rumor a normal turn on the remaining connection. Never revive
        // a withdrawn ticket or displace another publish for this.
        if session.pending.isEmpty, let accepted = session.accepted, order.count < Self.maximumTickets {
            transmit(accepted, now: now)
            presence?.replay = Self.key(of: accepted)
        }
        return false
    }

    func transmit(_ transmission: Transmission, now: LinkTime) {
        guard open else { return }
        let now = now.milliseconds
        // Inspect only the phone's own unnumbered controls, never socket
        // frames. A link retry can have a new timestamp, position and id.
        let control = transmission.unnumberedControl
        guard transmission.delivery == .durable else {
            let state = control?.type == .presence ? control?.text("state") : nil
            if let state {
                guard presence?.recipient == transmission.recipient, presenceSaid != state,
                      lines.indices.contains(where: handedReconciliation(to:)) else { return }
            }
            guard let wrap = wrapped(transmission, now: now) else { return }
            var taken = false
            for index in lines.indices where state == nil || handedReconciliation(to: index) {
                if hand(wrap, to: index, ticket: nil, transmission: transmission, now: now) { taken = true }
            }
            if taken, let state {
                presence?.wrapID = wrap.id
                presence?.said = state
            }
            if !taken { counters.ephemeralUnsent += 1 }
            return
        }
        let key = RelayHub.key(of: transmission)
        if tickets[key] != nil {
            // The link transmits the rumor again: one ticket, a new wrap.
            retire(key)
            counters.ticketsReplaced += 1
        }
        if order.count >= RelayHub.maximumTickets, let oldest = order.first {
            retire(oldest)
            counters.ticketsDropped += 1
        }
        tickets[key] = Ticket(transmission: transmission)
        if let session = presence, transmission.recipient == session.recipient, control?.type == .reconcile,
           control?.text("echo") == session.challenge, control?.number("wipe") == session.wipe {
            presence?.pending.insert(key)
        }
        order.append(key)
        attempt(key)
    }

    /// The ticket wants a wrap made: it takes its place among those that
    /// are ready. Nothing is made here.
    private func attempt(_ key: String) {
        guard open, let ticket = tickets[key], ticket.awaiting.isEmpty, !ready.contains(key) else { return }
        ready.append(key)
    }

    /// The owner's turn for the hub: **one** wrap is made, of the ticket
    /// that has waited longest, if fewer than `maximumInFlight` publishes
    /// wait for an answer and a relay is up. The owner asks `wantsTurn`
    /// afterwards and gives the next turn behind whatever reached it
    /// meanwhile.
    func turn(now: LinkTime) {
        guard open, lines.contains(where: { $0.isUp }) else { return }
        while inFlight < RelayHub.maximumInFlight, !ready.isEmpty {
            if launch(ready.removeFirst(), now: now.milliseconds) { return }
        }
    }

    /// Makes a new wrap of a ticket's rumor and hands it to every relay
    /// that is up. False: nothing was made (the ticket is gone, or a relay
    /// has its wrap already).
    private func launch(_ key: String, now: Int64) -> Bool {
        guard open, let ticket = tickets[key], ticket.awaiting.isEmpty else { return false }
        guard let wrap = wrapped(ticket.transmission, now: now) else {
            // The late relay's copy was already wrapped successfully
            // once. Back off on failure instead of posting another turn.
            if presence?.replay == key { reschedule(key, now: now) }
            else { retire(key) }
            return false
        }
        tickets[key]?.wraps += 1
        tickets[key]?.nextAt = nil
        var awaiting: [Int: String] = [:]
        for index in lines.indices where hand(wrap, to: index, ticket: key, transmission: ticket.transmission, now: now) {
            awaiting[index] = wrap.id
            if presence?.pending.contains(key) == true { presence?.connections[index] = lines[index].serial }
        }
        tickets[key]?.awaiting = awaiting
        // No relay's session could take it: it is made again after its delay.
        if awaiting.isEmpty { reschedule(key, now: now) }
        counters.peakInFlight = max(counters.peakInFlight, inFlight)
        return true
    }

    private func reschedule(_ key: String, now: Int64) {
        guard let ticket = tickets[key] else { return }
        let steps = timing.republishAfter
        let wait = steps.isEmpty ? 5_000 : steps[min(max(ticket.wraps, 1), steps.count) - 1]
        tickets[key]?.nextAt = now + wait
    }

    /// A relay answered an event it was handed.
    private func settle(_ eventID: String, accepted: Bool, relay index: Int, now: Int64) {
        guard let entry = lines[index].handed.removeValue(forKey: eventID) else { return }
        lines[index].silences = 0
        // Not kept or sent again, but whoever asked waits from here.
        if accepted, entry.ticket == nil, let question = entry.transmission, question.unnumberedControl?.type == .stateGet {
            self.accepted.append(question)
        }
        guard let key = entry.ticket, let ticket = tickets[key], ticket.awaiting[index] == eventID else { return }
        if accepted {
            // Published. The other relays that have this wrap are left to
            // answer it, each within its own time: a relay that stays
            // silent is still found silent (`upkeep`).
            counters.published += 1
            self.accepted.append(ticket.transmission)
            if presence?.pending.contains(key) == true { presence?.accepted = ticket.transmission }
            retire(key, withdrawn: false)
            return
        }
        tickets[key]?.awaiting[index] = nil
        if tickets[key]?.awaiting.isEmpty == true { reschedule(key, now: now) }
    }

    /// Ends a ticket. `withdrawn` (cancelled, replaced, given way): its
    /// wrap is given up at every relay that still has it. A ticket that
    /// ends because a relay accepted its wrap leaves the other relays to
    /// answer theirs.
    private func retire(_ key: String, withdrawn: Bool = true) {
        guard let ticket = tickets.removeValue(forKey: key) else { return }
        presence?.pending.remove(key)
        if presence?.replay == key { presence?.replay = nil }
        order.removeAll { $0 == key }
        ready.removeAll { $0 == key }
        guard withdrawn else { return }
        for (index, eventID) in ticket.awaiting {
            lines[index].handed[eventID] = nil
            lines[index].session.abandon(eventID)
        }
    }

    /// Nothing that waited for `recipient` is published afterwards: its
    /// pairing ended, or its chat is being erased (a wipe). That is every
    /// ticket for it, and every event for it a relay was handed and has not
    /// answered (a relay's session would transmit such an event once more
    /// after it asked for authentication). What is asked after this (a
    /// farewell, the session after a wipe) is new.
    func cancel(recipient: LinkPublicKey) {
        for key in order where tickets[key].map({ LinkText.same($0.transmission.recipient.hex, recipient.hex) }) == true {
            retire(key)
            counters.ticketsWithdrawn += 1
        }
        giveUpHanded { LinkText.same($0.recipient.hex, recipient.hex) }
        if presence?.recipient == recipient { endPresenceSession() }
    }

    /// Transmissions of this kind are withdrawn, wherever the hub still
    /// holds a copy of one: the tickets no relay has accepted, with their
    /// wraps at the relays that were handed them; **and what a relay was
    /// handed and has not answered when its ticket is gone**, because
    /// another relay accepted the publish first (that relay's session
    /// would transmit its copy once more after authentication). (The
    /// owner asks again for what it wants published after all.)
    func withdraw(where matches: (Transmission) -> Bool) {
        if let accepted = presence?.accepted, matches(accepted) { presence?.accepted = nil }
        for key in order where tickets[key].map({ matches($0.transmission) }) == true {
            counters.ticketsWithdrawn += 1
            retire(key)
        }
        giveUpHanded(where: matches)
    }

    /// Every event a relay was handed and has not answered that is a wrap
    /// of such a transmission is given up there, with or without a ticket:
    /// it is not expected any more, and the relay's session forgets it (it
    /// is not transmitted again after authentication).
    private func giveUpHanded(where matches: (Transmission) -> Bool) {
        for index in lines.indices {
            for (eventID, entry) in lines[index].handed where entry.transmission.map(matches) == true {
                lines[index].handed[eventID] = nil
                lines[index].session.abandon(eventID)
                counters.handedWithdrawn += 1
            }
        }
    }

    // MARK: Deletion requests

    /// Asks the relays to forget stored wraps that were dealt with (plan
    /// §4.4). Housekeeping: nothing waits for it.
    func requestDeletion(of wrapIDs: [String], now: LinkTime) {
        guard open else { return }
        for id in wrapIDs where !deletions.contains(id) { deletions.append(id) }
        if deletions.count > RelayHub.maximumDeletions { deletions.removeFirst(deletions.count - RelayHub.maximumDeletions) }
        if deletionsAt == nil, !deletions.isEmpty { deletionsAt = now.milliseconds + timing.deletionDelay }
    }

    private func flushDeletions(now: Int64) {
        deletionsAt = nil
        while !deletions.isEmpty {
            let batch = Array(deletions.prefix(Deletion.maximumEvents))
            deletions.removeFirst(batch.count)
            var entropy = self.entropy
            let event = try? Deletion.request(
                eventIDs: batch, ofKind: GiftWrap.durableKind, secret: identity, now: now / 1000, entropy: &entropy)
            self.entropy = entropy
            guard let event else { continue }
            counters.deletionsRequested += 1
            for index in lines.indices { _ = hand(event, to: index, ticket: nil, transmission: nil, now: now) }
        }
    }
}

extension Transmission {
    var unnumberedControl: ControlMessage? {
        guard rumor.kind == LinkEnvelope.controlKind, rumor.tagValues("seq").isEmpty else { return nil }
        return try? ControlMessage(content: rumor.content)
    }
}
