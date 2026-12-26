import BrigliaLink
import Foundation

/// The assistant's end of the phone link for tests: BrigliaLink's
/// `AssistantLink` (the state machine Briglia CLI drives, from the same
/// snapshot the app uses) with the smallest host that can pair a phone,
/// take its texts and answer them. It is attached to a `RelayRoom` as one
/// more client of the relay.
///
/// TEST ONLY. It is not Briglia: there is no model, no conversation and no
/// real storage (its "files" are a dictionary). What it proves about the
/// app is what the wire and `AssistantLink` prove; what Briglia CLI's own
/// host (`PhoneLinkService`) and its relay transport do is not exercised.
///
/// Not thread-safe: its owner calls it from the queue that owns the room.
public final class PeerAssistant {
    public struct Storage: LinkStorage {
        final class Disk {
            var files: [String: [UInt8]] = [:]
        }

        let disk = Disk()

        public init() {}

        public func load(_ file: LinkFile) -> LinkStored {
            disk.files[file.rawValue].map { .bytes($0) } ?? .absent
        }

        public mutating func save(_ file: LinkFile, _ bytes: [UInt8]) throws {
            disk.files[file.rawValue] = bytes
        }
    }

    public let secret: LinkSecretKey
    public let name: String
    public let relayAddress: String
    private let room: RelayRoom
    private let storage: Storage
    private var machine: AssistantLink
    private var intake = LinkIntake()
    private var session: RelaySession
    private var client: Int?
    private var entropy = SystemEntropy()
    /// (The app's engine-sync slice; the CLI's S11) more relays the
    /// stand-in is on, beside its first one: as the computer dials the old
    /// set and the new one while phones adopt a relay change. Each is a
    /// room of its own with its own subscription; what the stand-in
    /// publishes goes to every one of them.
    private struct Extra {
        let room: RelayRoom
        var session: RelaySession
        var client: Int?
        var pending: [String] = []
    }
    private var extras: [Extra] = []

    /// Answers every text with "Echo: <text>".
    public var echo = false
    /// (The app's fifth slice; the CLI's S10.) The files phones sent, in the
    /// order they were taken (each once), and what each is answered with.
    public struct ReceivedFile: Sendable {
        public let itemID: String
        public let description: DirectMessage.FileDescription
        public let inline: String?
        public let attachedTo: String?
        public let name: String?
        public let fileClass: LinkEnvelope.FileClass?
    }
    public private(set) var files: [ReceivedFile] = []
    /// What a file is answered with (the CLI keeps it first: `buffered`
    /// when it waits for its caption, `message` when it is a message).
    public var fileOutcome: (ReceivedFile) -> CarrierOutcome = { file in file.attachedTo == nil ? .saved(.message) : .saved(.buffered) }
    /// The next texts are not saved: the phone is told `not_saved` and
    /// sends them again.
    public var failNextCarriers = 0
    /// The next texts are refused: the phone is told `refused`, with this
    /// code, and does not send them again.
    public var refuseNext = 0
    public static let refusalCode = "test"
    /// The item ids of the texts that were refused, each once.
    public private(set) var refusedIDs: [String] = []
    /// Carrier id → the text, as "the conversation" of this stand-in.
    public private(set) var carriers: [String: String] = [:]
    /// The texts taken, in the order they were taken: each one once.
    public private(set) var texts: [String] = []
    /// The item ids of those texts, in the same order.
    public private(set) var textIDs: [String] = []
    public private(set) var paired: [LinkDevice] = []
    public private(set) var unpaired: [String] = []
    public private(set) var counted: [String: Int] = [:]
    /// What happened, for the command-line peer's output: a word and details.
    public var onEvent: (String, [(String, String)]) -> Void = { _, _ in }

    // MARK: Settings, Status and Stop (the app's third slice; the CLI's stage S8)
    //
    // The stand-in answers the phone's typed requests the way the CLI does
    // (`PhoneLinkService` at `2ad57185`): a `state_get` with one unnumbered
    // `state` to the asking phone alone, holding the sections it asked for;
    // a `command`, `route_set` or `stop` with a `result` in that phone's
    // numbered stream, then the receipt settled (`finishEffect`). What it
    // answers is the test's to say. It runs nothing.

    /// The sections of the `state` it answers with, by name.
    public var stateSections: [String: LinkJSON] = PeerAssistant.defaultSections()
    /// When false, a request is kept unanswered (`heldRequests`) until
    /// `answerHeldRequests`.
    public var answerRequests = true
    /// Like CLI 0.2.83 and older: a request with `caps` is refused unheard.
    public var refusesCaps = false
    /// Every request heard, in order.
    public private(set) var requests: [ControlMessage] = []
    public private(set) var heldRequests: [InboundItem] = []
    /// What a `command`, `route_set` or `stop` comes to.
    public var resultFor: (ControlMessage) -> (ok: Bool, code: String, lines: [String]) = { message in
        (true, "done", ["Done: " + (message.text("line") ?? message.type.rawValue)])
    }

    // (The app's fourth slice; the CLI's S9a and S9b.) Keys, servers,
    // sign-in: a request with a secret is ended with `finishRequest` (its
    // record), a numbered one with `finishEffect`, a question that changes
    // nothing with a numbered `provider_result` to the asking phone alone
    // (as `PhoneLinkService` does). The stand-in checks nothing with any
    // provider.

    /// What a provider request comes to: ok, code, status, state.
    public var providerFor: (ControlMessage) -> (ok: Bool, code: String, status: String?, state: LinkJSON?) = { message in
        switch message.type {
        case .serverCheck:
            return (true, "checked", nil, .object([.init("protocol", .string("chat")), .init("models", .array([.string("mock-model")]))]))
        case .signIn where message.text("action") == "start":
            return (true, "waiting", nil, .object([
                .init("attempt", .string("attempt-1")), .init("state", .string("waiting")), .init("mode", .string("paste")),
                .init("expires_at", .integer(4_000_000_000)), .init("url", .string("https://auth.example.invalid/authorize?x=1")),
            ]))
        default:
            return (true, "applied", "applied", nil)
        }
    }
    /// The secrets the stand-in received (a key, a sign-in address), in
    /// order: the tests' positive control that a secret did reach the
    /// computer. Test only.
    public private(set) var secretsReceived: [String] = []

    public init(name: String, relayAddress: String, room: RelayRoom, storage: Storage = Storage(), secret: LinkSecretKey? = nil) {
        var entropy = SystemEntropy()
        self.secret = secret ?? LinkSecretKey.generate(entropy: &entropy)
        self.name = name
        self.relayAddress = relayAddress
        self.room = room
        self.storage = storage
        machine = AssistantLink(assistant: self.secret.publicKey, storage: storage)
        let filter = RelayFilter(kinds: [GiftWrap.durableKind, GiftWrap.ephemeralKind], recipients: [self.secret.publicKey.hex])
        session = RelaySession(address: relayAddress, subscription: "peer", filter: filter)
    }

    public var publicKey: LinkPublicKey { secret.publicKey }
    public var devices: [LinkDevice] { machine.devices }
    public var storageInUse: Storage { storage }

    /// Starts (or starts again, as after a restart of the computer): the
    /// link's recovery with this host's answers, then the relay.
    public func start(now: LinkTime) {
        machine = AssistantLink(assistant: secret.publicKey, storage: storage)
        intake = LinkIntake()
        let lookups = machine.beginRecovery()
        let results = lookups.map { ($0.receipt, lookup($0.carrierID)) }
        if let client { room.detach(client) }
        session.connectionDown()
        let attached = room.attach { [weak self] frame in self?.pendingFrames.append(frame) }
        client = attached
        send(session.connectionUp(), now: now)
        for index in extras.indices { attachExtra(index, now: now) }
        run(machine.finishRecovery(results, now: now, entropy: &entropy), now: now)
        drainFrames(now: now)
    }

    /// (Engine-sync slice) the stand-in is on this relay too, from now on.
    public func listen(on room: RelayRoom, address: String, now: LinkTime) {
        let filter = RelayFilter(kinds: [GiftWrap.durableKind, GiftWrap.ephemeralKind], recipients: [secret.publicKey.hex])
        extras.append(Extra(room: room, session: RelaySession(address: address, subscription: "peer", filter: filter)))
        if client != nil { attachExtra(extras.count - 1, now: now) }
        drainFrames(now: now)
    }

    /// (Engine-sync slice) the stand-in leaves its first relay (the old set
    /// is no longer dialled): it reads and publishes on the others only.
    public func leaveFirstRelay() {
        if let client { room.detach(client) }
        client = nil
        session.connectionDown()
        leftFirst = true
    }
    private var leftFirst = false

    private func attachExtra(_ index: Int, now: LinkTime) {
        if let old = extras[index].client { extras[index].room.detach(old) }
        extras[index].session.connectionDown()
        extras[index].pending = []
        let attached = extras[index].room.attach { [weak self] frame in self?.extras[index].pending.append(frame) }
        extras[index].client = attached
        sendExtra(index, extras[index].session.connectionUp(), now: now)
    }

    private func sendExtra(_ index: Int, _ outputs: [RelaySession.Output], now: LinkTime) {
        for output in outputs {
            switch output {
            case .transmit(let frame):
                if let client = extras[index].client { extras[index].room.receive(Array(frame.utf8), from: client, now: now) }
            case .event(let wrap):
                take(wrap, now: now)
            case .published, .caughtUp, .subscriptionEnded, .refused:
                break
            }
        }
    }

    /// (Engine-sync slice) announces a relay set to every paired phone, as
    /// the CLI does (`PhoneLinkService.upkeepRelays`: a numbered control
    /// `relays {version, set}` in every phone's stream).
    public func announceRelays(_ set: [String], version: Int64, now: LinkTime) throws {
        let message = try ControlMessage(.relays, [.init("version", .integer(version)), .init("set", .array(set.map { .string($0) }))])
        run(try machine.post(.control(message), to: .everyDevice, now: now, entropy: &entropy), now: now)
        drainFrames(now: now)
    }

    /// (Engine-sync slice) the presence each phone last said, by device key
    /// (`presence {state}`: ephemeral, never stored), and the push
    /// registrations taken, in order.
    public private(set) var presence: [String: String] = [:]
    public private(set) var presenceHeard: [String] = []
    public private(set) var pushRegistrations: [(device: String, token: String, capability: String, environment: String)] = []
    /// What a `push_register` is answered with (`ok` or `storage` at the CLI).
    public var pushAnswer: (ok: Bool, code: String) = (true, "ok")

    /// The computer is off: nothing is read from the relay.
    public func stop() {
        if let client { room.detach(client) }
        client = nil
        session.connectionDown()
        for index in extras.indices {
            if let extra = extras[index].client { extras[index].room.detach(extra) }
            extras[index].client = nil
            extras[index].session.connectionDown()
        }
    }

    public var isRunning: Bool { client != nil || extras.contains { $0.client != nil } }

    /// Frames the relay had for us while we were inside a call: taken in
    /// order once the call is done (the relay answers a publish inside the
    /// very call that makes it).
    private var pendingFrames: [String] = []
    private var draining = false

    /// Called by the owner after anything that may have made the relay
    /// send us frames (a client's frame, a replay).
    public func drainFrames(now: LinkTime) {
        guard !draining else { return }
        draining = true
        defer { draining = false }
        var more = true
        while more {
            more = false
            while !pendingFrames.isEmpty {
                let frame = pendingFrames.removeFirst()
                guard client != nil else { continue }
                let outputs = session.received(Array(frame.utf8), secret: secret, now: now, entropy: &entropy)
                send(outputs, now: now)
                more = true
            }
            for index in extras.indices {
                while !extras[index].pending.isEmpty {
                    let frame = extras[index].pending.removeFirst()
                    guard extras[index].client != nil else { continue }
                    let outputs = extras[index].session.received(Array(frame.utf8), secret: secret, now: now, entropy: &entropy)
                    sendExtra(index, outputs, now: now)
                    more = true
                }
            }
        }
    }

    private func send(_ outputs: [RelaySession.Output], now: LinkTime) {
        for output in outputs {
            switch output {
            case .transmit(let frame):
                if let client { room.receive(Array(frame.utf8), from: client, now: now) }
            case .event(let wrap):
                take(wrap, now: now)
            case .published, .caughtUp, .subscriptionEnded, .refused:
                break
            }
        }
    }

    private func take(_ wrap: NostrEvent, now: LinkTime) {
        let gate = machine
        guard case .opened(let opened) = intake.take(wrap, recipient: secret, now: now, admits: { gate.admitsSigner($0, now: now) }) else {
            return
        }
        if deaf {
            // (Fourth slice, round 1, R2) heard and not taken: the session
            // the phone asks for is never answered, and what it published
            // meanwhile is recorded (its control types).
            if case .control(let message) = opened.envelope.body {
                heardWhileDeaf.append(message.type.rawValue)
            } else {
                heardWhileDeaf.append("entry")
            }
            return
        }
        run(machine.receive(opened, now: now, entropy: &entropy), now: now)
    }

    /// (Fourth slice, round 1, R2) while true, the stand-in hears what
    /// reaches it and takes none of it (no session is answered).
    public var deaf = false
    /// The control types (or "entry") of what reached it while deaf.
    public private(set) var heardWhileDeaf: [String] = []

    // MARK: What the operator does

    /// Opens a pairing and returns the text of the QR code.
    public func offer(now: LinkTime) throws -> String {
        let secret = try machine.startPairing(now: now, entropy: &entropy)
        let offer = try PairingOffer(
            assistant: self.secret.publicKey, relays: [relayAddress], secret: secret, name: name,
            expiresAt: now.seconds + PairingOffer.lifetimeSeconds)
        return try offer.payload()
    }

    /// (Fifth slice) the assistant sends a file to every paired phone: by
    /// its description (an upload the test made), or inline (`base64`: the
    /// stored bytes, through the relays).
    public func postFile(
        _ description: DirectMessage.FileDescription, inline base64: String? = nil, name: String?, fileClass: LinkEnvelope.FileClass?,
        role: LinkEnvelope.Role = .assistant, now: LinkTime
    ) throws {
        let body: LinkEnvelope.Body = base64.map { .inlineFile(description, $0) } ?? .file(description)
        run(try machine.post(body, role: role, to: .everyDevice, now: now, entropy: &entropy, fileName: name, fileClass: fileClass), now: now)
        drainFrames(now: now)
    }

    /// The assistant says something by itself, to every paired phone.
    public func post(_ text: String, role: LinkEnvelope.Role = .assistant, now: LinkTime) throws {
        run(try machine.post(.chat(text), role: role, to: .everyDevice, now: now, entropy: &entropy), now: now)
        drainFrames(now: now)
    }

    /// Removes a phone on the computer: "Remove" (its chat stays on the
    /// phone), or with `erase` "Remove and erase".
    public func unpair(_ device: LinkPublicKey, erase: Bool = false, now: LinkTime) throws {
        run(try machine.unpair(device, erase: erase, now: now), now: now)
        drainFrames(now: now)
    }

    /// `/deleteuserdata` on the computer.
    public func wipe(now: LinkTime) throws {
        carriers = [:]
        run(try machine.wipe(now: now, entropy: &entropy), now: now)
        drainFrames(now: now)
    }

    /// Answers the requests that were kept (`answerRequests` false). The
    /// ones that are not `included` stay open.
    public func answerHeldRequests(now: LinkTime, where included: (ControlMessage) -> Bool = { _ in true }) {
        let held = heldRequests
        heldRequests = []
        for item in held {
            guard case .request(let message) = item.kind else { continue }
            guard included(message) else {
                heldRequests.append(item)
                continue
            }
            run(answer(item, message, now: now), now: now)
        }
        drainFrames(now: now)
    }

    /// "Read `state` again", to every paired phone (`state_changed`).
    public func stateChanged(now: LinkTime) throws {
        let hint = try ControlMessage(.stateChanged, [])
        for device in machine.devices {
            run(try machine.unnumbered(hint, to: device.key, now: now), now: now)
        }
        drainFrames(now: now)
    }

    /// "A task began" or "it ended", to every paired phone (`status`).
    public func say(working: Bool, now: LinkTime) throws {
        let word = try ControlMessage(.status, [.init("state", .string(working ? "working" : "idle"))])
        for device in machine.devices {
            run(try machine.unnumbered(word, to: device.key, now: now), now: now)
        }
        drainFrames(now: now)
    }

    /// A `state` sent to a phone that did not ask for it (or under an id it
    /// never used): the phone must not take it.
    public func sendState(id: String, to device: LinkPublicKey, now: LinkTime) throws {
        guard let message = state(id: id, sections: Array(stateSections.keys).sorted(), device: device) else { throw LinkFailure.transport }
        run(try machine.unnumbered(message, to: device, now: now), now: now)
        drainFrames(now: now)
    }

    public func tick(now: LinkTime) {
        guard isRunning else { return }
        run(machine.tick(now: now, entropy: &entropy), now: now)
        drainFrames(now: now)
    }

    // MARK: The host

    private func lookup(_ carrierID: String) -> LookupResult {
        carriers[carrierID] == nil ? .absent : .found(.message)
    }

    private func run(_ effects: [AssistantEffect], now: LinkTime) {
        var queue = effects
        while !queue.isEmpty {
            switch queue.removeFirst() {
            case .transmit(let transmission):
                guard client != nil || extras.contains(where: { $0.client != nil }), let wrap = try? GiftWrap.wrap(
                    transmission.rumor, author: secret, recipient: transmission.recipient, delivery: transmission.delivery,
                    now: now.seconds, entropy: &entropy) else { continue }
                // The room is in memory and always there: one publish is
                // enough, and the link itself sends again what a phone
                // does not acknowledge.
                if let client {
                    for case .transmit(let frame) in session.publish(wrap) {
                        room.receive(Array(frame.utf8), from: client, now: now)
                    }
                }
                for index in extras.indices {
                    guard let extra = extras[index].client else { continue }
                    for case .transmit(let frame) in extras[index].session.publish(wrap) {
                        extras[index].room.receive(Array(frame.utf8), from: extra, now: now)
                    }
                }
            case .process(let item):
                queue += handle(item, now: now)
            case .lookup(let lookup):
                queue += machine.lookupResult(lookup.receipt, self.lookup(lookup.carrierID), now: now)
            case .notice(let device, let message):
                // (Engine-sync slice) as the CLI's host reads it: presence only.
                if message.type == .presence, let state = message.text("state") {
                    presence[device.hex] = state
                    presenceHeard.append(state)
                }
            case .paired(let device):
                paired.append(device)
                onEvent("paired", [("device", device.key.hex), ("name", device.name)])
            case .unpaired(let key):
                unpaired.append(key.hex)
                onEvent("unpaired", [("device", key.hex)])
            case .counted(let counter):
                counted[counter.rawValue, default: 0] += 1
            }
        }
    }

    private func handle(_ item: InboundItem, now: LinkTime) -> [AssistantEffect] {
        switch item.kind {
        case .chat(let text):
            guard let id = item.carrierID else { return [] }
            if failNextCarriers > 0 {
                failNextCarriers -= 1
                onEvent("not-saved", [("id", item.itemID)])
                return machine.carrierOutcome(item, .notSaved, now: now)
            }
            if refuseNext > 0 {
                refuseNext -= 1
                refusedIDs.append(item.itemID)
                onEvent("refused", [("id", item.itemID)])
                return machine.carrierOutcome(item, .saved(.refused(code: PeerAssistant.refusalCode)), now: now)
            }
            if carriers[id] != nil { return machine.carrierOutcome(item, .saved(.message), now: now) }
            carriers[id] = text
            texts.append(text)
            textIDs.append(item.itemID)
            onEvent("text", [("device", item.device.hex), ("id", item.itemID), ("text", text)])
            var effects = machine.carrierOutcome(item, .saved(.message), now: now)
            if echo, let reply = try? machine.post(.chat("Echo: " + text), role: .assistant, to: .everyDevice, now: now, entropy: &entropy) {
                effects += reply
            }
            return effects
        case .file(let description, let attachedTo):
            return took(item, ReceivedFile(itemID: item.itemID, description: description, inline: nil, attachedTo: attachedTo,
                                           name: item.fileName, fileClass: item.fileClass), now: now)
        case .inlineFile(let description, let base64, let attachedTo):
            return took(item, ReceivedFile(itemID: item.itemID, description: description, inline: base64, attachedTo: attachedTo,
                                           name: item.fileName, fileClass: item.fileClass), now: now)
        case .request(let message):
            requests.append(message)
            onEvent("request", [("type", message.type.rawValue), ("id", item.itemID)])
            // (Fourth slice) the secret is noted when the request arrives,
            // answered or held (the tests' positive control).
            if [.keyAdd, .keyReplace, .serverSave, .serverCheck, .signIn].contains(message.type),
               let secret = message.text(message.type == .signIn ? "address" : "key") { secretsReceived.append(secret) }
            if refusesCaps, message.has("caps") { return [] }
            guard answerRequests else {
                heldRequests.append(item)
                return []
            }
            return answer(item, message, now: now)
        }
    }

    private func took(_ item: InboundItem, _ file: ReceivedFile, now: LinkTime) -> [AssistantEffect] {
        if !files.contains(where: { $0.itemID == file.itemID }) {
            files.append(file)
            onEvent("file", [("id", file.itemID), ("name", file.name ?? ""), ("of", file.attachedTo ?? "")])
        }
        return machine.carrierOutcome(item, fileOutcome(file), now: now)
    }

    private func answer(_ item: InboundItem, _ message: ControlMessage, now: LinkTime) -> [AssistantEffect] {
        switch message.type {
        case .stateGet:
            let names = (message.value("sections")?.arrayValue ?? []).compactMap(\.stringValue)
            guard let state = state(id: item.itemID, sections: names, device: item.device),
                  let effects = try? machine.unnumbered(state, to: item.device, now: now) else { return [] }
            return effects
        case .keyAdd, .keyReplace, .serverSave, .serverCheck, .removal, .signIn, .computerLogin:
            // (The secret field: `address` in `siwc finish`, `key` elsewhere.)
            let answer = providerFor(message)
            var members: [LinkJSON.Member] = [.init("id", .string(item.itemID)), .init("ok", .bool(answer.ok)), .init("code", .string(answer.code))]
            if let status = answer.status { members.append(.init("status", .string(status))) }
            if let state = answer.state { members.append(.init("state", state)) }
            guard let reply = try? ControlMessage(.providerResult, members) else { return [] }
            let outcome = ItemOutcome.result(ok: answer.ok, code: answer.code)
            switch item.requestClass {
            case .secretMutation?:
                return machine.finishRequest(item, outcome: outcome, reply: reply, now: now, entropy: &entropy)
            case .mutation?:
                return machine.finishEffect(item, outcome: outcome, reply: reply, now: now, entropy: &entropy)
            default:
                // A question: one numbered answer to the asking phone.
                return (try? machine.post(.control(reply), to: .only(item.device), now: now, entropy: &entropy)) ?? []
            }
        case .pushRegister:
            // (Engine-sync slice) as `PhoneLinkService` at `9ed790d5`: saved
            // for the phone, then settled with a `result` (`ok` or `storage`),
            // no lines.
            if let token = message.text("token"), let capability = message.text("capability"),
               let environment = message.text("environment") {
                pushRegistrations.append((item.device.hex, token, capability, environment))
            }
            let answer = pushAnswer
            guard let result = try? ControlMessage(.result, [
                .init("id", .string(item.itemID)), .init("ok", .bool(answer.ok)), .init("code", .string(answer.code)),
                .init("lines", .array([])),
            ]) else { return [] }
            return machine.finishEffect(item, outcome: .result(ok: answer.ok, code: answer.code), reply: result, now: now, entropy: &entropy)
        case .command, .routeSet, .stop:
            let outcome = resultFor(message)
            guard let result = try? ControlMessage(.result, [
                .init("id", .string(item.itemID)), .init("ok", .bool(outcome.ok)), .init("code", .string(outcome.code)),
                .init("lines", .array(outcome.lines.map { .string($0) })),
            ]) else { return [] }
            return machine.finishEffect(item, outcome: .result(ok: outcome.ok, code: outcome.code), reply: result, now: now, entropy: &entropy)
        default:
            return []
        }
    }

    private func state(id: String, sections names: [String], device: LinkPublicKey) -> ControlMessage? {
        var sections: [LinkJSON.Member] = []
        for name in names where !sections.contains(where: { $0.name == name }) {
            if name == "phones" {
                sections.append(.init(name, .object([.init("list", .array(machine.devices.map { paired in
                    .object([
                        .init("name", .string(paired.name)), .init("paired_at", .integer(paired.pairedAt)),
                        .init("this_phone", .bool(paired.key.hex == device.hex)), .init("connected", .bool(true)),
                    ])
                }))])))
            } else if let value = stateSections[name] {
                sections.append(.init(name, value))
            }
        }
        return try? ControlMessage(.state, [.init("id", .string(id)), .init("v", .integer(1)), .init("sections", .object(sections))])
    }

    /// A document shaped as the CLI's `PhoneStateSnapshot` makes it (all
    /// the members it writes at `2ad57185`), with test values.
    public static func defaultSections() -> [String: LinkJSON] {
        func strings(_ list: [String]) -> LinkJSON { .array(list.map { .string($0) }) }
        let route = LinkJSON.object([
            .init("provider", .string("openrouter")), .init("model", .string("deepseek/deepseek-v4.1-flash-1017")),
            .init("effort", .string("high")), .init("basis", .string("or-1f2e3d")),
        ])
        return [
            "status": .object([
                .init("activity", .string("idle")), .init("steps", strings([])), .init("background", strings([])),
                .init("stopping", strings([])), .init("waiting_settings", strings([])),
                .init("memory", .string("📊 Context: 45k/250k (18%)")), .init("route", route), .init("version", .string("0.2.87")),
                .init("update", .string("Up to date (0.2.87).")),
            ]),
            "settings": .object([
                .init("keep_summaries", .string("10")), .init("prune_background", .bool(true)), .init("archive_inline", .bool(false)),
                .init("gpt_patch", .bool(true)), .init("web_reading", .string("openrouter")), .init("free_search", .bool(true)),
                .init("web_researcher", .bool(true)), .init("helpers", .bool(true)), .init("voice", .string("local")),
                .init("update_check", .bool(true)), .init("your_name", .string("Alex")), .init("assistant_name", .string("Bree")),
                .init("route", route),
            ]),
            "providers": .object([.init("list", .array([
                .object([.init("id", .string("chatgpt")), .init("configured", .bool(false)), .init("active", .bool(false))]),
                .object([.init("id", .string("opencode")), .init("configured", .bool(false)), .init("active", .bool(false))]),
                .object([
                    .init("id", .string("openrouter")), .init("configured", .bool(true)), .init("active", .bool(true)),
                    .init("model", .string("deepseek/deepseek-v4.1-flash-1017")), .init("effort", .string("high")),
                ]),
                .object([.init("id", .string("openai")), .init("configured", .bool(false)), .init("active", .bool(false))]),
            ]))]),
            "models": .object([
                .init("provider", .string("openrouter")),
                .init("list", .array([
                    .object([.init("id", .string("deepseek/deepseek-v4.1-flash-1017")), .init("label", .string("DeepSeek V4.1 Flash"))]),
                    .object([.init("id", .string("openai/gpt-6.2-sol")), .init("label", .string("GPT-6.2 Sol"))]),
                ])),
                .init("other_allowed", .bool(true)),
            ]),
            "hosts": .object([
                .init("applies", .bool(true)), .init("model", .string("deepseek/deepseek-v4.1-flash-1017")),
                .init("state", .string("pinned")), .init("hosts", strings(["Together", "Fireworks"])),
                .init("choices", strings(["default", "automatic"])), .init("preset_host", .string("Together")),
                .init("basis", .string("or-1f2e3d")),
            ]),
            "assistants": .object([.init("lines", strings([]))]),
        ]
    }
}

// Explicit delivery controls for the in-memory phone integration tests.
// The normal request handler and every legacy fixture stay unchanged.
extension PeerAssistant {
    func loseFirstDelivery(_ text: String, now: LinkTime) throws {
        _ = try machine.post(.chat(text), role: .assistant, to: .everyDevice, now: now, entropy: &entropy)
    }

    func delegatedOffer(_ association: LinkAssociation, main: PeerAssistant, now: LinkTime) throws -> PairingOffer {
        guard devices.isEmpty else { throw LinkFailure.notReady }
        machine = AssistantLink(assistant: publicKey, storage: storage) { [weak main] in
            guard let main, case .bytes(let bytes) = main.storage.load(.pairings),
                  let membership = try? MainMembership(computer: main.publicKey, pairings: bytes) else { return nil }
            return DelegationAuthority(main: membership, target: association.target)
        }
        _ = machine.beginRecovery()
        run(machine.finishRecovery([], now: now, entropy: &entropy), now: now)
        return try machine.startDelegatedPairing(association, relays: [relayAddress], name: name, now: now, entropy: &entropy)
    }

    func finishHeldOperation(_ request: ControlMessage, result: AssistantOperationResult,
                             omitReply: Bool = false, now: LinkTime) throws {
        guard let index = heldRequests.firstIndex(where: { $0.itemID == request.requestID }) else {
            throw LinkFailure.unknownReceipt
        }
        let item = heldRequests.remove(at: index)
        let reply = omitReply ? nil : try result.reply(to: request)
        let outcome = ItemOutcome.result(ok: result.code.ok, code: result.code.rawValue)
        run(machine.finishEffect(item, outcome: outcome, reply: reply, now: now, entropy: &entropy), now: now)
        drainFrames(now: now)
    }

    /// What the computer says after a restart in the middle of a request, or,
    /// with a code, about one it doesn't accept at all. No result either way.
    func loseHeldOperation(_ request: ControlMessage, refused code: String? = nil, now: LinkTime) throws {
        guard let index = heldRequests.firstIndex(where: { $0.itemID == request.requestID }) else {
            throw LinkFailure.unknownReceipt
        }
        let outcome = code.map { ItemOutcome.refused(code: $0) } ?? .uncertain
        run(machine.finishEffect(heldRequests.remove(at: index), outcome: outcome, now: now, entropy: &entropy), now: now)
        drainFrames(now: now)
    }

    func deliverOperationControl(_ message: ControlMessage, to device: LinkPublicKey, now: LinkTime) throws {
        if message.type == .providerResult {
            run(try machine.post(.control(message), to: .only(device), now: now, entropy: &entropy), now: now)
        } else {
            run(try machine.unnumbered(message, to: device, now: now), now: now)
        }
        drainFrames(now: now)
    }
}
