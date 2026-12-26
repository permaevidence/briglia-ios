import BrigliaLink
import Foundation
@testable import PeerCore
import XCTest

/// Only the model adapter is test-specific. Each slot has its own front,
/// host, in-memory link document, device and SQLite connection.
private final class PeerRouterEndpoint: AssistantEnrollmentEndpoint, EnrollmentPeer, ComputerRemovalEndpoint {
    let slot: LinkSlot
    let front: ChatFront
    let keys = MemoryKeyStore()
    let disk = MemoryDisk()
    let chat: SQLiteChatStore
    var onChange: (() -> Void)?
    var scannerConsent: ScannerConsent?
    private(set) var scans = 0

    init(slot: LinkSlot, world: TestWorld, hop: ManualHop) throws {
        self.slot = slot
        guard let url = URL(string: "%3Amemory%3A"), url.path == ":memory:" else { throw TestFailure.injected }
        let chat = SQLiteChatStore(url: url, clock: world.clock, slot: slot, preparing: true)
        self.chat = chat
        let storage = MemoryLinkStorage(disk: disk)
        if let key = slot.assistant {
            // A reserved additional slot must already have an empty document.
            var link = PhoneLink(device: key, storage: storage)
            link.start()
            guard !link.forget(now: world.clock.current).isEmpty else { throw TestFailure.injected }
        }
        var config = PhoneHost.Configuration()
        config.slot = slot
        config.runsTicker = false
        config.assistantDiscovery = true
        let keys = self.keys
        front = ChatFront(hop: { hop.add($0) }) { report in
            PhoneHost(keys: keys, storage: storage, chat: chat, factory: world.factory,
                      clock: world.clock, configuration: config, report: report)
        }
        front.onChange = { [weak self] in self?.onChange?() }
        front.onHost { host in
            await host.start()
            // Deliver startup in FIFO order before a later queue drain can
            // resume on the main actor. No host state is supplied by the test.
            await MainActor.run { hop.deliverBatch() }
        }
    }

    @MainActor var enrollmentFront: ChatFront? { front.ended ? nil : front }
    private var state: PhoneHost.Snapshot { front.snapshot }
    var stateKnown: Bool { front.hasReported && !state.indeterminate && !front.ended }
    @MainActor var enrollmentLive: Bool {
        guard let scope = front.scope else { return false }
        return stateKnown && state.phase == .paired && state.reconciled && state.relaysUp > 0 &&
            state.device == scope.device && state.assistant == scope.assistant &&
            !state.mustErase && !state.unsettledDeletions.contains(scope.assistant)
    }
    @MainActor var enrollmentVacant: Bool {
        stateKnown && state.phase == .unpaired && !state.mustErase && state.unsettledDeletions.isEmpty &&
            state.removedWhilePairing == nil
    }
    @MainActor var pendingEnrollmentDevice: String? {
        guard stateKnown, state.phase == .pairing, state.assistant == slot.assistant?.hex else { return nil }
        return state.device
    }
    @MainActor func withdrawEnrollment(device: String) {
        guard pendingEnrollmentDevice == device else { return }
        front.onHost { host in await host.giveUp(device: device) }
    }
    /// "Not now": the removal stays on the list and its main connected.
    @MainActor func remove(assistant: String, pairing: String, erase: Bool) async -> Bool { false }
    @MainActor
    func transfer(_ target: AssistantIdentity, using access: AssistantDesk.Access,
                  to destination: EnrollmentPeer, intent: EnrollmentIntent) async -> Bool {
        XCTFail("Unkeyed enrollment entered the keyed transfer path")
        return false
    }

    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) {
        scans += 1
        guard slot == .legacy, scans == 1 else {
            XCTFail("Unexpected second scan")
            completion(.withdrawn)
            return
        }
        if let scannerConsent {
            let ticket = PairingTicket()
            guard scannerConsent.bind(code, ticket: ticket, cancel: { [weak self] in
                self?.front.cancel(ticket)
            }) else { return completion(.withdrawn) }
            front.pair(code: code, ticket: ticket) { refusal in
                XCTAssertNil(refusal)
                completion(refusal == nil ? nil : .storage)
            }
            return
        }
        front.pair(code: code) { refusal in
            XCTAssertNil(refusal)
            completion(refusal == nil ? nil : .storage)
        }
    }
    var pairing: PairingWait? {
        guard stateKnown, state.phase == .pairing, let expiry = state.pairingExpires else { return nil }
        return PairingWait(name: state.assistantName, expires: Date(timeIntervalSince1970: Double(expiry)))
    }
    var pairingRemoved: String? { front.removal }
    func pairingID(for id: String) -> String? { front.pairing(with: id) }
    func chatID(for id: String) -> String? { pairingID(for: id) == nil ? nil : front.chatIdentity }
    func composerGeneration(for id: String) -> Int { front.deletions(of: id) }

    var assistants: [Assistant] {
        guard stateKnown, state.phase == .paired, let id = state.assistant else { return [] }
        let activity = RemoteMapping.assistantState(online: state.reconciled && state.relaysUp > 0,
            offlineSince: .distantPast, status: front.remote?.state?.status, stateAt: front.remote?.stateAt)
        return [Assistant(id: id, name: state.assistantName, computer: "", version: "", state: activity,
                          unread: 0, preview: front.rows.last?.text ?? "", accent: .sage)]
    }
    func remote(for id: String) -> RemoteView? {
        guard id == state.assistant, let report = front.remote else { return nil }
        return RemoteMapping.view(report)
    }
    func assistantOperations(for id: String) -> AssistantDesk.Report? {
        id == state.assistant ? front.remote?.operations : nil
    }
    @MainActor
    func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access) async -> Bool {
        await front.assistantIntent(intent, using: access)
    }
    func send(_ draft: Draft, to id: String) {
        guard pairingID(for: id) != nil else { return XCTFail("Wrong send destination") }
        XCTAssertNotNil(front.send(draft.text))
    }
    func messages(for id: String) -> [ChatMessage] {
        front.display(for: id).live.compactMap { row in
            guard let uuid = UUID(uuidString: row.localID) else { XCTFail("Invalid chat row ID"); return nil }
            return ChatMessage(id: uuid, row.direction == .outgoing ? .user : .assistant,
                               at: Date(timeIntervalSince1970: Double(row.sentAt) / 1000), row.text)
        }
    }
}

// Unused AssistantLink controls have no connection to app services.
extension PeerRouterEndpoint {
    var notice: String? { nil }
    func dismissNotice() { XCTFail() }
    func cancelPairing() { XCTFail() }
    func dismissPairingRemoved() { XCTFail() }
    func forget(assistantID: String, pairing: String?) { XCTFail() }
    func deleteChat(assistantID: String) { XCTFail() }
    func markRead(assistantID: String) { XCTFail() }
    func composer(for id: String) -> ComposerState { ComposerState() }
    func compose(_ text: String, for id: String) { XCTFail() }
    func record(_ on: Bool, for id: String) { XCTFail() }
    func setFullQuality(_ on: Bool, for id: String) { XCTFail() }
    func attach(_ file: PickedFile, for id: String) { XCTFail() }
    func detach(_ fileID: UUID, for id: String) { XCTFail() }
    func sendComposed(to id: String, compressTooLarge: Bool) { XCTFail() }
    func sendRecording(_ audio: PickedFile?, to id: String, compressTooLarge: Bool, voiceOnly: Bool) { XCTFail() }
    func choose(_ choice: Choice, in messageID: UUID, assistantID: String) { XCTFail() }
    func retry(_ messageID: UUID, assistantID: String) { XCTFail() }
    func stop(assistantID: String) { XCTFail() }
    func perform(_ action: AssistantAction, assistantID: String) { XCTFail() }
    func update(_ settings: AssistantSettings, assistantID: String) { XCTFail() }
    func status(for id: String) -> StatusSnapshot { StatusSnapshot() }
    func settings(for id: String) -> AssistantSettings { AssistantSettings() }
    func providers(for id: String) -> [ProviderOption] { [] }
    func models(for id: String, providerID: String) -> [ModelOption] { [] }
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { [] }
    func relays(for id: String) -> [Relay] { [] }
    func addProvider(_ request: ProviderRequest, assistantID: String, completion: @escaping (ProviderCheck) -> Void) { XCTFail() }
    func removeProvider(_ providerID: String, assistantID: String) { XCTFail() }
    func chatGPTSignInURL(assistantID: String) -> URL { URL(string: "about:blank")! }
    func finishChatGPTSignIn(assistantID: String, completion: @escaping (ProviderCheck) -> Void) { XCTFail() }
    func rename(assistantID: String, to name: String) { XCTFail() }
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? { XCTFail(); return nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { XCTFail(); return nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
    func refreshRemote(assistantID: String) { XCTFail() }
    func hostPicker(open: Bool, assistantID: String) { XCTFail() }
    func hostRetry(assistantID: String) { XCTFail() }
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
}

private extension ManualHop {
    @MainActor func deliverBatch() {
        for _ in 0..<min(count, 64) { take(0)() }
    }
}

@MainActor
private final class PeerRouterLab {
    typealias Router = AssistantLinkRouter
    typealias Fire = @MainActor () async -> Void
    let world: TestWorld
    let peer: PeerAssistant
    let hop = ManualHop()
    let directory: ComputerDirectory
    let resolved: ComputerDirectory
    let extraKey: LinkPublicKey
    var mainID: String { directory.computer.hex }
    var target: AssistantIdentity { directory.entries[1].identity }
    var report: AssistantDesk.Report? { router.assistantOperations(for: mainID) }
    var operations: [ControlMessage] {
        world.act { _, main, _ in main.requests.filter { $0.has("operation") } }
    }

    private(set) var router: Router!
    private(set) var slots: [LinkSlot] = [.legacy]
    private(set) var opened: [LinkSlot] = []
    private(set) var reservations: [LinkPublicKey] = []
    private(set) var endpoints: [LinkSlot: PeerRouterEndpoint] = [:]
    private var approvals: [LinkPublicKey] = []
    private var alarm: (id: Int, delay: Int64, fire: Fire)?
    let removals = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var sequence = 0
    private var turn: Task<Void, Never>?
    private var expected: AssistantOperationResult?
    private var sentGrant = false
    private var secret: String?

    init() throws {
        let world = TestWorld(clock: ManualClock())
        self.world = world
        let peer = world.addAssistant(name: "Work")
        self.peer = peer
        let computer = world.act { _, main, _ in main.publicKey }
        let key = world.act(on: peer) { other, _ in other.publicKey }
        extraKey = key
        func roster(_ key: LinkPublicKey?) throws -> ComputerDirectory {
            let main = try AssistantIdentity(id: "default", generation: "primary", key: computer)
            let work = try AssistantIdentity(id: "work", generation: "second", key: key)
            return try ComputerDirectory(computer: computer, revision: 3, name: "Desktop", reason: nil, entries: [
                .init(identity: main, character: .bree, name: "Bree", state: .free),
                .init(identity: work, character: .ginger, name: "Work", state: .free)
            ])
        }
        directory = try roster(nil)
        resolved = try roster(key)
    }

    deinit { try? FileManager.default.removeItem(at: removals) }

    // The creation tests supply fixed peer identities on the world's relay.
    // These are the two expected rosters *after* the one create commits.
    init(world: TestWorld, peer: PeerAssistant, directory: ComputerDirectory, resolved: ComputerDirectory) throws {
        self.world = world
        self.peer = peer
        self.directory = directory
        self.resolved = resolved
        extraKey = try XCTUnwrap(resolved.entries.last?.identity.key)
    }

    private func open(_ slot: LinkSlot) throws -> Router.Endpoint {
        opened.append(slot)
        guard slots.contains(slot), endpoints[slot] == nil else { throw TestFailure.injected }
        let endpoint = try PeerRouterEndpoint(slot: slot, world: world, hop: hop)
        endpoints[slot] = endpoint
        return Router.Endpoint(link: endpoint)
    }

    private func reserve(_ key: LinkPublicKey) throws -> LinkSlot {
        reservations.append(key)
        XCTAssertTrue(sentGrant, "Destination requested before delivery of the private grant")
        XCTAssertNotNil(expected)
        XCTAssertEqual(report?.enrollmentResult, expected)
        XCTAssertEqual(report?.enrolling, target)
        guard key == extraKey, slots == [.legacy] else { throw TestFailure.injected }
        slots.append(.additional(key))
        return .additional(key)
    }

    func wait(_ event: String, file: StaticString = #filePath, line: UInt = #line,
              until done: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        repeat {
            hop.deliverBatch()
            if done() { return }
            await Task.yield()
        } while clock.now < deadline
        XCTFail("Timed out waiting for \(event)", file: file, line: line)
        throw TestFailure.injected
    }

    func start(firstKeys: Bool) async throws {
        let json = directory.json
        world.act { _, main, _ in
            main.stateSections["assistants"] = .object([.init("computer", json)])
            main.echo = true
        }
        world.act(on: peer) { other, _ in other.echo = true }

        // The lab dedicates slot-0 to the primary scan. Only the router
        // can grow this catalog, by reserving the proven extra key.
        let factory = Router.Factory(slots: { [unowned self] in slots },
            open: { [unowned self] in try open($0) },
            association: { [unowned self] in $0 == directory.computer ? .legacy : nil },
            reserve: { [unowned self] in try reserve($0) },
            enrollmentAssociation: { [unowned self] key in
                guard key == extraKey else { throw TestFailure.injected }
                if let endpoint = endpoints[.additional(key)], endpoint.keys.current != nil {
                    throw LinkSlotFactory.Failure.inconsistentSlot
                }
                return slots.contains(.additional(key)) ? .additional(key) : nil
            }, removals: removals)
        router = Router(factory: factory, now: { [world] in world.clock.current.seconds },
                        consent: { [unowned self] offer in
                            approvals.append(offer.assistant)
                            return approvals == [directory.computer]
                        }, schedule: { $0() })
        try await wait("initial vacant primary") { router.stateKnown && endpoints[.legacy]?.enrollmentVacant == true }
        var accepted = false
        router.pair(code: try world.offer()) { problem in
            XCTAssertNil(problem)
            accepted = problem == nil
        }
        try await wait("authenticated primary, status and unkeyed directory") {
            accepted && report?.access != nil && report?.directory == directory && report?.refreshing == false &&
                router.assistants.first?.state == .idle && router.pairing == nil
        }
        assertPrimaryOnly()
        router.onChange = { [weak self] in self?.checkPublication() }
        let schedule: AutomaticEnrollment.Wake = { [unowned self] delay, fire in
            XCTAssertNil(alarm?.id)
            sequence += 1
            let id = sequence
            alarm = (id, delay, fire)
            return { [weak self] in if self?.alarm?.id == id { self?.alarm = nil } }
        }
        if firstKeys { router.observeEnrollment(firstKeys: true, using: schedule) }
        else { router.observeEnrollment(using: schedule) }
    }

    // Inspect the actual published values. AssistantDesk.Report redacts
    // reflection, so inspect its public records explicitly.
    private func checkPublication() {
        XCTAssertTrue(router.pairing == nil, "Inherited pairing became a manual approval")
        guard let secret else { return }
        func check(_ text: String?) {
            guard let text else { return }
            XCTAssertFalse(text.contains(PairingOffer.scheme) || text.contains(secret), "Private offer exposed")
        }
        check(router.notice)
        check(router.pairingRemoved)
        for row in router.assistants {
            check(row.name)
            check(row.preview)
            for message in router.messages(for: row.id) { check(message.text) }
            if let view = router.remote(for: row.id) { check(String(reflecting: view)) }
            guard let report = router.assistantOperations(for: row.id) else { continue }
            XCTAssertTrue(report.pending == nil && report.receipt == nil && report.deferred == nil)
            check(report.enrolling?.json.encoded())
            check(report.directory?.json.encoded())
            if let result = report.enrollmentResult {
                XCTAssertEqual(row.id, mainID)
                XCTAssertEqual(result, expected)
                check(result.json.encoded())
            }
        }
    }

    func assertPrimaryOnly() {
        XCTAssertEqual(slots, [.legacy])
        XCTAssertEqual(opened, [.legacy])
        XCTAssertTrue(reservations.isEmpty)
        XCTAssertEqual(approvals, [directory.computer])
        XCTAssertEqual(endpoints[.legacy]?.scans, 1)
        XCTAssertEqual(endpoints[.legacy]?.keys.saves, 1)
        XCTAssertEqual(router.assistants.map(\.id), [mainID])
        XCTAssertNil(router.capture(extraKey.hex))
        XCTAssertTrue(world.act(on: peer) { other, _ in other.devices.isEmpty && other.paired.isEmpty })
    }

    private func fire(after seconds: Int64) throws {
        let next = try XCTUnwrap(alarm)
        XCTAssertEqual(next.delay, seconds)
        XCTAssertNil(turn)
        alarm = nil
        world.clock.advance(seconds: Double(seconds))
        turn = Task { @MainActor [weak self] in
            await next.fire()
            self?.turn = nil
        }
    }

    struct Reply {
        let request: ControlMessage
        let result: AssistantOperationResult
        let association: LinkAssociation
        let grant: ControlMessage
    }

    func begin() async throws -> Reply {
        let access = try XCTUnwrap(report?.access)
        world.act { _, main, _ in main.answerRequests = false }
        try fire(after: 0)
        try await wait("scheduler to send one unkeyed operation") {
            turn == nil || (report?.enrolling == target && !operations.isEmpty)
        }
        XCTAssertNotNil(turn, "Scheduler returned before the peer replied")
        assertPrimaryOnly()
        XCTAssertEqual(operations.count, 1)
        let request = try XCTUnwrap(operations.first)
        let device = try XCTUnwrap(world.device)
        let operation = try AssistantOperation(request: request, assistant: directory.computer, pairing: device.pairingGeneration)
        XCTAssertEqual(operation.target, target)
        XCTAssertNil(operation.target.key)
        XCTAssertEqual(operation.revision, directory.revision)
        let result = try AssistantOperationResult(for: operation, code: .applied,
            resolved: resolved.entries[1].identity, revision: directory.revision)
        expected = result
        let association = try LinkAssociation(request: request, result: result, main: device)
        XCTAssertEqual(association.mainPhone.hex, access.owner.scope.device)
        XCTAssertEqual(association.mainPairing, access.owner.pairing)
        XCTAssertNotEqual(association.device, device.key)
        let other = peer
        let grant = try world.act { _, main, now in
            let offer = try other.delegatedOffer(association, main: main, now: now)
            return try AssistantEnrollment.grant(for: request, result: result, offer: offer, now: now)
        }
        let payload = try XCTUnwrap(grant.value("grant")?.member("offer")?.stringValue)
        secret = LinkBase64URL.encode(try PairingOffer(payload: payload).secret)
        return Reply(request: request, result: result, association: association, grant: grant)
    }

    func receipt(_ reply: Reply) throws {
        try world.act { _, main, now in
            try main.finishHeldOperation(reply.request, result: reply.result, now: now)
            main.answerRequests = true
        }
    }

    func grant(_ reply: Reply, barrier: String? = nil) throws {
        sentGrant = true
        try world.act { _, main, now in
            try main.deliverOperationControl(reply.grant, to: reply.association.mainPhone, now: now)
            if let barrier { try main.post(barrier, now: now) }
        }
    }

    func receiptAlone(_ reply: Reply) async throws {
        try receipt(reply)
        try await wait("router publication of the numbered receipt alone") {
            report?.enrollmentResult == reply.result && endpoints[.legacy]?.front.snapshot.storedThrough == 1
        }
        XCTAssertNotNil(turn)
        XCTAssertEqual(report?.enrolling, target)
        XCTAssertTrue(router.messages(for: mainID).isEmpty)
        assertPrimaryOnly()
    }

    func cancel() async throws {
        let outcome = await router.removals.start(directory.computer, erase: false, in: router)
        XCTAssertEqual(outcome, .unfinished)
        try await wait("withdrawal of the scheduled intent") { turn == nil && report?.enrolling == nil }
        XCTAssertNil(alarm?.id)
        assertPrimaryOnly()
    }

    func stop() async throws {
        defer {
            let other = peer
            world.act { _, main, _ in other.stop(); main.stop() }
            world.settle()
            XCTAssertEqual(world.connections, 0)
        }
        let owners = endpoints.compactMapValues { $0.front.remote?.operations.access?.owner }
        let histories = endpoints.mapValues { $0.front.rows }
        router?.onChange = nil
        router?.background()
        turn?.cancel()
        for endpoint in endpoints.values { endpoint.front.onHost { host in await host.stop() } }
        try await wait("all hosts stopped and scheduler returned") {
            turn == nil && endpoints.values.allSatisfy { $0.front.ended }
        }
        // The stopped hosts have released the stores to the test. A new
        // connection would inspect a different in-memory database.
        for (slot, owner) in owners {
            let endpoint = try XCTUnwrap(endpoints[slot])
            let journal = try endpoint.chat.assistantJournal(owner)
            XCTAssertEqual(journal.computer, directory.computer)
            XCTAssertEqual(journal.identity, resolved.entries[slot == .legacy ? 0 : 1].identity)
            XCTAssertTrue(journal.pending == nil && journal.receipt == nil && journal.attempts.isEmpty)
            let foreign = slot == .legacy ? extraKey.hex : mainID
            guard case .value(let rows) = endpoint.chat.rows(of: owner.scope.assistant),
                  case .value(let others) = endpoint.chat.rows(of: foreign) else { throw TestFailure.injected }
            XCTAssertTrue(rows == histories[slot])
            XCTAssertTrue(others.isEmpty)
            if let secret {
                let bytes = try XCTUnwrap(endpoint.disk.bytes(.app))
                XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(secret))
                let record = try journal.encoded()
                XCTAssertFalse(record.contains(secret))
            }
        }
    }

    func join(_ reply: Reply) async throws {
        let original = try XCTUnwrap(router.capture(mainID))
        let access = try XCTUnwrap(report?.access)
        // Let the router's own refresh clear the discovery rate limit.
        world.clock.advance(seconds: 2)
        let json = resolved.json
        world.act { _, main, _ in main.stateSections["assistants"] = .object([.init("computer", json)]) }
        try grant(reply)
        try await wait("scheduled handoff to return after both halves") { turn == nil }
        XCTAssertEqual(reservations, [extraKey])
        let extra = try XCTUnwrap(endpoints[.additional(extraKey)], "Both halves must open the resolved slot")
        XCTAssertEqual(extra.keys.current?.publicKey, reply.association.device, "Destination did not redeem the grant")
        try await wait("router to rediscover the exact keyed roster at the original revision") {
            report?.access != access && report?.directory == resolved && report?.refreshing == false
        }
        try await wait("authenticated extra to become routable") {
            extra.enrollmentLive && router.capture(extraKey.hex) != nil &&
                router.assistantOperations(for: extraKey.hex)?.refreshing == false
        }
        XCTAssertEqual(router.capture(mainID), original)
        XCTAssertEqual(report?.access?.owner, access.owner)
        XCTAssertNil(report?.enrolling)
        XCTAssertNil(alarm?.id)
        XCTAssertTrue(router.stateKnown)
        XCTAssertEqual(router.assistants.map(\.id), [mainID, extraKey.hex])
        let destination = try XCTUnwrap(router.capture(extraKey.hex))
        XCTAssertEqual(destination.pairing, reply.association.device.hex)
        XCTAssertNotEqual(destination.chat, original.chat)
        XCTAssertTrue(router.activeLink(for: destination) === extra)
        let device = try XCTUnwrap(world.act(on: peer) { other, _ in other.devices.first })
        let owner = try XCTUnwrap(router.assistantOperations(for: extraKey.hex)?.access?.owner)
        XCTAssertEqual(owner.scope, extra.front.scope)
        XCTAssertEqual(owner.pairing, device.pairingGeneration)
        XCTAssertEqual(device.association, reply.association)
        XCTAssertEqual(device.key, reply.association.device)
        XCTAssertEqual(world.act(on: peer) { other, _ in other.paired.map(\.key) }, [reply.association.device])
        XCTAssertNil(world.device?.association)
        XCTAssertTrue(router.messages(for: mainID).isEmpty)
        XCTAssertTrue(router.messages(for: extraKey.hex).isEmpty)
    }

    func exchangeMarkers(_ reply: Reply) async throws {
        let main = try XCTUnwrap(endpoints[.legacy])
        let extra = try XCTUnwrap(endpoints[.additional(extraKey)])
        router.send(Draft(text: "primary-only"), to: mainID)
        router.send(Draft(text: "extra-only"), to: extraKey.hex)
        try await wait("both peers to acknowledge and echo their own marker") {
            main.front.snapshot.storedThrough == 2 && extra.front.snapshot.storedThrough == 1 &&
                main.front.rows.first?.state == .accepted && extra.front.rows.first?.state == .accepted &&
                world.device?.acknowledged == 2 && world.act(on: peer) { other, _ in other.devices.first?.acknowledged == 1 }
        }
        XCTAssertTrue(world.texts == ["primary-only"])
        XCTAssertTrue(world.act(on: peer) { other, _ in other.texts == ["extra-only"] })
        for (endpoint, id, marker) in [(main, mainID, "primary-only"), (extra, extraKey.hex, "extra-only")] {
            let messages = router.messages(for: id)
            XCTAssertTrue(messages.map(\.text) == [marker, "Echo: " + marker])
            XCTAssertEqual(messages.map(\.sender), [.user, .assistant])
            XCTAssertTrue(endpoint.front.rows.allSatisfy { $0.scope == endpoint.front.scope && $0.kind == .text })
            XCTAssertEqual(endpoint.keys.saves, 1)
        }

        // Disconnect only the primary peer from the memory relay. Its
        // membership record remains intact for the extra's authority check.
        let originalRows = main.front.rows
        let destination = try XCTUnwrap(router.capture(extraKey.hex))
        world.act { _, main, _ in main.stop() }
        router.send(Draft(text: "extra-independent"), to: extraKey.hex)
        try await wait("extra chat to settle while the primary peer is stopped") {
            extra.front.snapshot.storedThrough == 2 && extra.front.rows.count == 4 &&
                extra.front.rows[2].state == .accepted &&
                world.act(on: peer) { other, _ in other.devices.first?.acknowledged == 2 }
        }
        XCTAssertFalse(world.act { _, main, _ in main.isRunning })
        XCTAssertTrue(world.texts == ["primary-only"])
        XCTAssertTrue(main.front.rows == originalRows)
        XCTAssertEqual(router.capture(extraKey.hex), destination)
        XCTAssertTrue(world.act(on: peer) { other, _ in other.texts == ["extra-only", "extra-independent"] })
        XCTAssertTrue(router.messages(for: extraKey.hex).map(\.text) == [
            "extra-only", "Echo: extra-only", "extra-independent", "Echo: extra-independent"
        ])
        XCTAssertEqual(main.keys.current?.publicKey, reply.association.mainPhone)
        XCTAssertEqual(extra.keys.current?.publicKey, reply.association.device)
        XCTAssertEqual(world.act { _, main, _ in main.paired.map(\.key) }, [reply.association.mainPhone])
        XCTAssertEqual(slots, [.legacy, .additional(extraKey)])
        XCTAssertEqual(opened, slots)
        XCTAssertEqual(reservations, [extraKey])
        XCTAssertEqual(approvals, [directory.computer])
        XCTAssertEqual(main.scans, 1)
        XCTAssertEqual(extra.scans, 0)
        XCTAssertEqual(operations.count, 1)
        XCTAssertFalse(world.act(on: peer) { other, _ in other.requests.contains { $0.has("operation") } })
        XCTAssertNil(alarm?.id)
        checkPublication()
    }

    func legacyRefresh() async throws {
        let access = try XCTUnwrap(report?.access)
        turn = Task { @MainActor [self] in
            let accepted = await router.enrollAssistant(target, using: access)
            XCTAssertFalse(accepted)
            turn = nil
        }
        try await wait("direct request to refuse the unkeyed row") { turn == nil }
        XCTAssertTrue(operations.isEmpty)
        assertPrimaryOnly()
        try fire(after: 2)
        try await wait("ordinary directory refresh without enrollment") {
            turn == nil && report?.access != access && report?.directory == directory && report?.refreshing == false
        }
        router.send(Draft(text: "still-primary"), to: mainID)
        try await wait("primary chat with first keys disabled") {
            router.messages(for: mainID).count == 2 && endpoints[.legacy]?.front.rows.first?.state == .accepted
        }
        XCTAssertTrue(router.messages(for: mainID).map(\.text) == ["still-primary", "Echo: still-primary"])
        XCTAssertTrue(operations.isEmpty)
        assertPrimaryOnly()
    }
}

private extension PeerRouterLab {
    // The scanner needs a model store. Keep its update readings in memory.
    final class ScanDefaults: UserDefaults {
        private var values: [String: Any] = [:]
        override func data(forKey key: String) -> Data? { values[key] as? Data }
        override func stringArray(forKey key: String) -> [String]? { values[key] as? [String] }
        override func set(_ value: Any?, forKey key: String) { values[key] = value }
    }

    func install(_ owner: RouterInstallation, supportsEnrollment: Bool,
                 duringStartup: () -> Void) async throws {
        let json = directory.json
        world.act { _, main, _ in
            main.stateSections["assistants"] = .object([.init("computer", json)])
            main.echo = true
        }
        world.act(on: peer) { other, _ in other.echo = true }
        let gate = ScannerConsent()
        router = owner.synchronous(consent: { [unowned self] offer in
            approvals.append(offer.assistant)
            return approvals == [directory.computer] && gate.consume(offer)
        }, scanner: gate) { scanner in
            XCTAssertTrue(scanner === gate)
            XCTAssertNil(owner.installed)
            duringStartup()
            var factory = Router.Factory(slots: { [unowned self] in slots },
                open: { [unowned self] slot in
                    let endpoint = try open(slot)
                    endpoints[slot]?.scannerConsent = scanner
                    return endpoint
                },
                association: { [unowned self] in $0 == directory.computer ? .legacy : nil },
                reserve: { [unowned self] in try reserve($0) }, removals: removals)
            if supportsEnrollment {
                factory.enrollmentAssociation = { [unowned self] key in
                    guard key == extraKey, endpoints[.additional(key)]?.keys.current == nil else {
                        throw LinkSlotFactory.Failure.inconsistentSlot
                    }
                    return slots.contains(.additional(key)) ? .additional(key) : nil
                }
            }
            return factory
        }
        XCTAssertTrue(owner.installed === router)
        try await wait("installed primary ready for scanning") {
            router.stateKnown && endpoints[.legacy]?.enrollmentVacant == true
        }
        let defaults = try XCTUnwrap(ScanDefaults(suiteName: UUID().uuidString))
        let store = AppStore(link: router, isLive: true, updateDefaults: defaults, scannerConsent: gate)
        let scanner = PairingScanner(now: { [world] in world.clock.current.seconds })
        scanner.open(store)
        scanner.read(try world.offer(), input: scanner.input, camera: true)
        let review = try XCTUnwrap(scanner.review)
        XCTAssertEqual(review.assistant, mainID)
        scanner.connect(review.id)
        try await wait("confirmed primary and reachable unkeyed assistant") {
            scanner.ready != nil && report?.access != nil && report?.directory == directory &&
                report?.refreshing == false && router.assistants.first?.state == .idle && router.pairing == nil
        }
        XCTAssertNil(scanner.problem)
        XCTAssertEqual(scanner.ready, store.captureChat(mainID))
        scanner.close()
        XCTAssertNil(gate.active)
        assertPrimaryOnly()
        router.onChange = { [weak self] in self?.checkPublication() }
    }

    var installedWake: AutomaticEnrollment.Wake {
        { [unowned self] delay, fire in
            XCTAssertNil(alarm?.id)
            sequence += 1
            let id = sequence
            alarm = (id, delay, fire)
            return { [weak self] in if self?.alarm?.id == id { self?.alarm = nil } }
        }
    }

    var scheduledDelay: Int64? { alarm?.delay }

    func refreshWithoutDirectory() async throws {
        let access = try XCTUnwrap(report?.access)
        let stale = try XCTUnwrap(alarm?.fire)
        world.clock.advance(seconds: 2)
        try world.act { _, main, now in
            // A legacy text label cannot grant structured directory access.
            main.stateSections["assistants"] = .object([.init("lines", .array([.string("computer_v1")]))])
            try main.stateChanged(now: now)
        }
        try await wait("legacy reply to fresh discovery") {
            report?.access != nil && report?.access != access && report?.refreshing == false
        }
        XCTAssertNil(report?.directory)
        // It has given its list before, so it may only have been busy: asked
        // for it again soon, and nothing else until then.
        XCTAssertEqual(scheduledDelay, 2)
        turn = Task { @MainActor [weak self] in
            await stale()
            self?.turn = nil
        }
        try await wait("cancelled wake to return") { turn == nil }
        XCTAssertEqual(scheduledDelay, 2)
    }

    func assertPrimaryChat() async throws {
        router.send(Draft(text: "only-primary"), to: mainID)
        try await wait("primary echo without enrollment") {
            router.messages(for: mainID).count == 2 && endpoints[.legacy]?.front.rows.first?.state == .accepted
        }
        XCTAssertTrue(router.messages(for: mainID).map(\.text) == ["only-primary", "Echo: only-primary"])
        XCTAssertTrue(operations.isEmpty)
        assertPrimaryOnly()
    }
}

final class PeerRouterTests: XCTestCase {
    @MainActor
    private func paired(firstKeys: Bool = true) async throws -> PeerRouterLab {
        let lab = try PeerRouterLab()
        addTeardownBlock { try await lab.stop() }
        try await lab.start(firstKeys: firstKeys)
        return lab
    }

    @MainActor
    func testPeerRouterReceiptThenGrantOpensOneSlotAndRoutesBothChats() async throws {
        let lab = try await paired()
        let reply = try await lab.begin()
        try await lab.receiptAlone(reply)
        try await lab.join(reply)
        try await lab.exchangeMarkers(reply)
    }

    @MainActor
    func testPeerRouterRemovalAfterReceiptRejectsLateGrant() async throws {
        let lab = try await paired()
        let reply = try await lab.begin()
        try await lab.receiptAlone(reply)
        try await lab.cancel()
        try lab.grant(reply, barrier: "after-cancellation")
        try await lab.wait("main chat after late grant") { lab.router.messages(for: lab.mainID).count == 1 }
        XCTAssertTrue(lab.router.messages(for: lab.mainID).map(\.text) == ["after-cancellation"])
        XCTAssertEqual(lab.operations.count, 1)
        lab.assertPrimaryOnly()
    }

    @MainActor
    func testPeerRouterGrantAloneCannotOpenSlotOrSurviveARemoval() async throws {
        let lab = try await paired()
        let reply = try await lab.begin()
        try lab.grant(reply, barrier: "before-receipt")
        try await lab.wait("numbered message following the grant") { lab.router.messages(for: lab.mainID).count == 1 }
        XCTAssertTrue(lab.router.messages(for: lab.mainID).map(\.text) == ["before-receipt"])
        XCTAssertNil(lab.report?.enrollmentResult)
        XCTAssertEqual(lab.report?.enrolling, lab.target)
        lab.assertPrimaryOnly()
        try await lab.cancel()
        try lab.receipt(reply)
        try await lab.wait("late numbered receipt") { lab.endpoints[.legacy]?.front.snapshot.storedThrough == 2 }
        XCTAssertNil(lab.report?.enrollmentResult)
        XCTAssertEqual(lab.operations.count, 1)
        lab.assertPrimaryOnly()
    }

    @MainActor
    func testPeerRouterDefaultSchedulerOnlyRefreshesUnkeyedRow() async throws {
        let lab = try await paired(firstKeys: false)
        try await lab.legacyRefresh()
    }

    @MainActor
    private func installed(supportsEnrollment: Bool = true,
                           duringStartup: (RouterInstallation) -> Void = { _ in }) async throws
        -> (PeerRouterLab, RouterInstallation) {
        let lab = try PeerRouterLab()
        addTeardownBlock { try await lab.stop() }
        let owner = RouterInstallation(now: { [clock = lab.world.clock] in clock.current.seconds })
        try await lab.install(owner, supportsEnrollment: supportsEnrollment) { duringStartup(owner) }
        return (lab, owner)
    }

    @MainActor
    func testInstalledFirstKeyOptInRoutesBothChatsDespiteDuplicateDefaultStart() async throws {
        let (lab, owner) = try await installed()
        owner.startAutomaticEnrollment(lab.router, firstKeys: true, using: lab.installedWake)
        XCTAssertEqual(lab.scheduledDelay, 0)
        owner.startAutomaticEnrollment(lab.router) { _, _ in XCTFail("Replaced opt-in"); return {} }
        let reply = try await lab.begin()
        try await lab.receiptAlone(reply)
        try await lab.join(reply)
        try await lab.exchangeMarkers(reply)
    }

    @MainActor
    func testInstalledFirstKeyDefaultResistsReentrantAndLaterOptIn() async throws {
        let (lab, owner) = try await installed()
        let schedule = lab.installedWake
        var reentered = false
        owner.startAutomaticEnrollment(lab.router) { [weak owner, weak lab] delay, fire in
            if !reentered, let owner, let lab {
                reentered = true
                owner.startAutomaticEnrollment(lab.router, firstKeys: true) { _, _ in
                    XCTFail("Reentrant opt-in")
                    return {}
                }
            }
            return schedule(delay, fire)
        }
        XCTAssertTrue(reentered)
        XCTAssertEqual(lab.scheduledDelay, 2)
        owner.startAutomaticEnrollment(lab.router, firstKeys: true) { _, _ in XCTFail("Replaced default"); return {} }
        try await lab.legacyRefresh()
    }

    @MainActor
    func testInstalledFirstKeyRefusedAndForeignStartsCannotClaimEnrollment() async throws {
        var refused: AssistantLinkRouter?
        let unexpected: AutomaticEnrollment.Wake = { _, _ in XCTFail("Unowned enrollment"); return {} }
        // A second installed router with unavailable storage would wake
        // immediately for catalog recovery if a foreign start were accepted.
        let unavailable = AssistantLinkRouter.Factory(
            slots: { throw TestFailure.injected }, open: { _ in throw TestFailure.injected },
            association: { _ in throw TestFailure.injected }, reserve: { _ in throw TestFailure.injected })
        let foreign = RouterInstallation()
        let other = foreign.synchronous(consent: { _ in false }, scanner: nil) { _ in unavailable }
        XCTAssertTrue(foreign.installed === other)
        XCTAssertTrue(other.needsCatalogRecovery)
        let (lab, owner) = try await installed { starting in
            let nested = starting.synchronous(consent: { _ in false }, scanner: nil) { _ in
                XCTFail("Reentered the installation factory")
                return unavailable
            }
            XCTAssertTrue(nested.installationRefused)
            starting.startAutomaticEnrollment(nested, firstKeys: true, using: unexpected)
            starting.startAutomaticEnrollment(other, firstKeys: true, using: unexpected)
            refused = nested
        }
        let stale = try XCTUnwrap(refused)
        XCTAssertFalse(stale === lab.router)
        owner.startAutomaticEnrollment(stale, firstKeys: true, using: unexpected)
        owner.startAutomaticEnrollment(other, firstKeys: true, using: unexpected)
        foreign.startAutomaticEnrollment(lab.router, firstKeys: true, using: unexpected)
        XCTAssertNil(lab.scheduledDelay)
        XCTAssertTrue(lab.operations.isEmpty)
        owner.startAutomaticEnrollment(lab.router, using: lab.installedWake)
        try await lab.legacyRefresh()
    }

    @MainActor
    func testInstalledFirstKeyMissingEnrollmentAssociationOnlyRefreshes() async throws {
        let (lab, owner) = try await installed(supportsEnrollment: false)
        owner.startAutomaticEnrollment(lab.router, firstKeys: true, using: lab.installedWake)
        try await lab.legacyRefresh()
    }

    @MainActor
    func testInstalledFirstKeyLegacyReplyInvalidatesQueuedWakeAndKeepsChat() async throws {
        let (lab, owner) = try await installed()
        owner.startAutomaticEnrollment(lab.router, firstKeys: true, using: lab.installedWake)
        XCTAssertEqual(lab.scheduledDelay, 0)
        try await lab.refreshWithoutDirectory()
        try await lab.assertPrimaryChat()
    }

    @MainActor
    func testInstalledFirstKeyRemovalBlocksGrantAfterReceipt() async throws {
        let (lab, owner) = try await installed()
        owner.startAutomaticEnrollment(lab.router, firstKeys: true, using: lab.installedWake)
        let reply = try await lab.begin()
        try await lab.receiptAlone(reply)
        try await lab.cancel()
        try lab.grant(reply, barrier: "held-after-install")
        try await lab.wait("message beyond held grant") { lab.router.messages(for: lab.mainID).count == 1 }
        XCTAssertTrue(lab.router.messages(for: lab.mainID).map(\.text) == ["held-after-install"])
        XCTAssertEqual(lab.operations.count, 1)
        lab.assertPrimaryOnly()
    }
}

// The original adapter deliberately fails on a read. Scanner.finish and
// CreatedAssistant both select through AppStore, so forward the paired
// chat's view request here and keep the original controls unchanged.
private final class CreationChat: AssistantEnrollmentEndpoint, EnrollmentPeer, ComputerRemovalEndpoint {
    let base: PeerRouterEndpoint
    private(set) var reads: [String] = []

    init(_ base: PeerRouterEndpoint) { self.base = base }

    @MainActor func remove(assistant: String, pairing: String, erase: Bool) async -> Bool { false }

    func markRead(assistantID id: String) {
        guard base.front.scope?.assistant == id, base.pairingID(for: id) != nil else {
            return XCTFail("Selection reached the wrong host")
        }
        reads.append(id)
        base.front.view(assistant: nil)
    }

    var slot: LinkSlot { base.slot }
    var onChange: (() -> Void)? {
        get { base.onChange }
        set { base.onChange = newValue }
    }
    @MainActor var enrollmentFront: ChatFront? { base.enrollmentFront }
    @MainActor var enrollmentLive: Bool { base.enrollmentLive }
    @MainActor var enrollmentVacant: Bool { base.enrollmentVacant }
    @MainActor var pendingEnrollmentDevice: String? { base.pendingEnrollmentDevice }
    @MainActor func withdrawEnrollment(device: String) { base.withdrawEnrollment(device: device) }
    @MainActor func transfer(_ target: AssistantIdentity, using access: AssistantDesk.Access,
                             to destination: EnrollmentPeer, intent: EnrollmentIntent) async -> Bool {
        await base.transfer(target, using: access, to: destination, intent: intent)
    }
    @MainActor func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access) async -> Bool {
        await base.assistantIntent(intent, using: access)
    }
    func assistantOperations(for id: String) -> AssistantDesk.Report? { base.assistantOperations(for: id) }
    var stateKnown: Bool { base.stateKnown }
    var assistants: [Assistant] { base.assistants }
    var pairing: PairingWait? { base.pairing }
    var pairingRemoved: String? { base.pairingRemoved }
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) { base.pair(code: code, completion: completion) }
    func pairingID(for id: String) -> String? { base.pairingID(for: id) }
    func chatID(for id: String) -> String? { base.chatID(for: id) }
    func composerGeneration(for id: String) -> Int { base.composerGeneration(for: id) }
    func messages(for id: String) -> [ChatMessage] { base.messages(for: id) }
    func send(_ draft: Draft, to id: String) { base.send(draft, to: id) }
    func remote(for id: String) -> RemoteView? { base.remote(for: id) }
    func composer(for id: String) -> ComposerState { base.composer(for: id) }
    var notice: String? { base.notice }
    func dismissNotice() { base.dismissNotice() }
    func cancelPairing() { base.cancelPairing() }
    func dismissPairingRemoved() { base.dismissPairingRemoved() }
    func forget(assistantID id: String, pairing: String?) { base.forget(assistantID: id, pairing: pairing) }
    func deleteChat(assistantID id: String) { base.deleteChat(assistantID: id) }
    func compose(_ text: String, for id: String) { base.compose(text, for: id) }
    func record(_ on: Bool, for id: String) { base.record(on, for: id) }
    func setFullQuality(_ on: Bool, for id: String) { base.setFullQuality(on, for: id) }
    func attach(_ file: PickedFile, for id: String) { base.attach(file, for: id) }
    func detach(_ fileID: UUID, for id: String) { base.detach(fileID, for: id) }
    func sendComposed(to id: String, compressTooLarge: Bool) { base.sendComposed(to: id, compressTooLarge: compressTooLarge) }
    func sendRecording(_ audio: PickedFile?, to id: String, compressTooLarge: Bool, voiceOnly: Bool) {
        base.sendRecording(audio, to: id, compressTooLarge: compressTooLarge, voiceOnly: voiceOnly)
    }
    func choose(_ choice: Choice, in message: UUID, assistantID id: String) { base.choose(choice, in: message, assistantID: id) }
    func retry(_ message: UUID, assistantID id: String) { base.retry(message, assistantID: id) }
    func stop(assistantID id: String) { base.stop(assistantID: id) }
    func perform(_ action: AssistantAction, assistantID id: String) { base.perform(action, assistantID: id) }
    func update(_ settings: AssistantSettings, assistantID id: String) { base.update(settings, assistantID: id) }
    func status(for id: String) -> StatusSnapshot { base.status(for: id) }
    func settings(for id: String) -> AssistantSettings { base.settings(for: id) }
    func providers(for id: String) -> [ProviderOption] { base.providers(for: id) }
    func models(for id: String, providerID: String) -> [ModelOption] { base.models(for: id, providerID: providerID) }
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { base.models(for: id, kind: kind) }
    func relays(for id: String) -> [Relay] { base.relays(for: id) }
    func addProvider(_ request: ProviderRequest, assistantID id: String, completion: @escaping (ProviderCheck) -> Void) {
        base.addProvider(request, assistantID: id, completion: completion)
    }
    func removeProvider(_ key: String, assistantID id: String) { base.removeProvider(key, assistantID: id) }
    func chatGPTSignInURL(assistantID id: String) -> URL { base.chatGPTSignInURL(assistantID: id) }
    func finishChatGPTSignIn(assistantID id: String, completion: @escaping (ProviderCheck) -> Void) {
        base.finishChatGPTSignIn(assistantID: id, completion: completion)
    }
    func rename(assistantID id: String, to name: String) { base.rename(assistantID: id, to: name) }
    func run(_ command: PhoneCommand, assistantID id: String) -> UUID? { base.run(command, assistantID: id) }
    func changeRoute(_ change: RouteChange.Change, assistantID id: String) -> UUID? { base.changeRoute(change, assistantID: id) }
    func changeRoute(_ change: RouteChange.Change, assistantID id: String, chat: String?) -> UUID? {
        base.changeRoute(change, assistantID: id, chat: chat)
    }
    func refreshRemote(assistantID id: String) { base.refreshRemote(assistantID: id) }
    func hostPicker(open: Bool, assistantID id: String) { base.hostPicker(open: open, assistantID: id) }
    func hostRetry(assistantID id: String) { base.hostRetry(assistantID: id) }
    func act(_ ask: RemoteDesk.Ask, assistantID id: String, chat: String?) -> UUID? {
        base.act(ask, assistantID: id, chat: chat)
    }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID id: String, chat: String?) -> UUID? {
        base.provider(ask, secret: secret, assistantID: id, chat: chat)
    }
}

private extension PeerRouterLab {
    @MainActor
    final class Creation {
        let lab: PeerRouterLab
        let main: PeerAssistant
        let initial: ComputerDirectory
        let owner: RouterInstallation
        let ui = ChatPresentation()
        let commits = MemoryDisk() // Separate from both of the phone's link documents.
        private(set) var store: AppStore!
        private(set) var primary: AssistantTarget!
        private var chats: [LinkSlot: CreationChat] = [:]
        private var creationReceipt: AssistantOperationResult?
        private var createAttempts = 0
        private var tapping: Task<Void, Never>?

        init() throws {
            let world = TestWorld(clock: ManualClock())
            let (main, other) = try world.act { room, builtIn, now in
                builtIn.stop()
                func fixed(_ name: String, _ byte: UInt8) throws -> PeerAssistant {
                    let key = try LinkSecretKey(bytes: Array(repeating: byte, count: 32))
                    return PeerAssistant(name: name, relayAddress: TestWorld.address, room: room, secret: key)
                }
                let main = try fixed("Bree", 11)
                main.start(now: now)
                return (main, try fixed("Work", 22))
            }
            self.main = main
            owner = RouterInstallation(now: { world.clock.current.seconds })
            let key = main.publicKey
            let first = try AssistantIdentity(id: "default", generation: "primary", key: key)
            let row = try ComputerDirectory.Entry(identity: first, character: .bree, name: "Bree", state: .free)
            initial = try ComputerDirectory(computer: key, revision: 2, name: "Desktop", reason: nil, entries: [row])
            func created(_ extra: LinkPublicKey?) throws -> ComputerDirectory {
                let identity = try AssistantIdentity(id: "work", generation: "second", key: extra)
                return try ComputerDirectory(computer: key, revision: 3, name: "Desktop", reason: nil, entries: [
                    row, .init(identity: identity, character: .ginger, name: "Work", state: .free)
                ])
            }
            lab = try PeerRouterLab(world: world, peer: other, directory: created(nil), resolved: created(other.publicKey))
        }

        // Share only the computer and the relay. Each installation still
        // scans main once and generates its own devices on its own hosts.
        init(sharing creator: Creation) throws {
            let source = creator.lab
            main = creator.main
            initial = creator.initial
            owner = RouterInstallation(now: { [clock = source.world.clock] in clock.current.seconds })
            lab = try PeerRouterLab(world: source.world, peer: source.peer,
                                    directory: source.directory, resolved: source.resolved)
        }

        // TestWorld drains its built-in peers. Pump our fixed-key pair on
        // the same queue, within the lab's bounded hop batches and deadline.
        func pump(_ event: String, file: StaticString = #filePath, line: UInt = #line,
                  until done: () -> Bool) async throws {
            let other = lab.peer
            try await lab.wait(event, file: file, line: line) {
                lab.world.act(on: main) { peer, now in
                    peer.drainFrames(now: now)
                    other.drainFrames(now: now)
                }
                return done()
            }
        }

        var requests: [ControlMessage] {
            lab.world.act(on: main) { peer, _ in peer.requests.filter { $0.has("operation") } }
        }

        var panel: AssistantPanel {
            AssistantPanel(assistants: store.assistants, selected: store.target, computers: store.pairedComputers)
        }

        func install(picker: Bool) async throws {
            let lab = self.lab
            let basis = try PickerBasis(computer: initial.computer, target: initial.entries[0].identity,
                                        basis: String(repeating: "a", count: 64))
            let model = try PickerModel(id: "small", label: "Small", efforts: [.high], defaultEffort: .high)
            let provider = try PickerProvider(id: "chatgpt", label: "ChatGPT", model: model.id, effort: .high, models: [model])
            let snapshot = try PickerSnapshot(context: basis, providers: [provider], active: provider.id)
            let json = initial.json
            lab.world.act(on: main) { peer, _ in
                peer.echo = true
                peer.stateSections["assistants"] = .object([.init("computer", json)])
                if picker { peer.stateSections["providers"] = .object([.init("picker", snapshot.json)]) }
            }
            let gate = ScannerConsent()
            lab.router = owner.synchronous(consent: { [unowned lab] offer in
                lab.approvals.append(offer.assistant)
                return lab.approvals == [lab.directory.computer] && gate.consume(offer)
            }, scanner: gate) { scanner in
                Router.Factory(slots: { [unowned lab] in lab.slots },
                    open: { [unowned self, unowned lab] slot in
                        _ = try lab.open(slot)
                        let endpoint = try XCTUnwrap(lab.endpoints[slot])
                        endpoint.scannerConsent = scanner
                        let chat = CreationChat(endpoint)
                        self.chats[slot] = chat
                        return Router.Endpoint(link: chat)
                    },
                    association: { [unowned lab] in $0 == lab.directory.computer ? .legacy : nil },
                    reserve: { [unowned lab] in try lab.reserve($0) },
                    enrollmentAssociation: { [unowned lab] key in
                        guard key == lab.extraKey, lab.endpoints[.additional(key)]?.keys.current == nil else {
                            throw LinkSlotFactory.Failure.inconsistentSlot
                        }
                        return lab.slots.contains(.additional(key)) ? .additional(key) : nil
                    }, removals: lab.removals)
            }
            XCTAssertTrue(owner.installed === lab.router)
            try await pump("vacant installed main") { lab.router.stateKnown && lab.endpoints[.legacy]?.enrollmentVacant == true }
            let defaults = try XCTUnwrap(ScanDefaults(suiteName: UUID().uuidString))
            store = AppStore(link: lab.router, isLive: true, updateDefaults: defaults, scannerConsent: gate)
            let scanner = PairingScanner(now: { [clock = lab.world.clock] in clock.current.seconds })
            scanner.open(store)
            let payload = try lab.world.act(on: main) { try $0.offer(now: $1) }
            scanner.read(payload, input: scanner.input, camera: true)
            let review = try XCTUnwrap(scanner.review)
            XCTAssertEqual(review.assistant, lab.mainID)
            scanner.connect(review.id)
            try await pump("one scanned chat and completed main-only discovery") {
                scanner.ready != nil && lab.report?.directory == initial && lab.report?.refreshing == false &&
                    store.current?.state == .idle && lab.router.pairing == nil
            }
            let target = try XCTUnwrap(scanner.ready)
            XCTAssertTrue(scanner.finish(target))
            primary = target
            XCTAssertEqual(store.target, target)
            XCTAssertEqual(store.aiReport(for: target)?.picker, picker ? snapshot : nil)
            XCTAssertNil(gate.active)
            XCTAssertEqual(chats[.legacy]?.reads, [lab.mainID])
            let reload = try XCTUnwrap(lab.router.onChange)
            var receivedEnrollmentReceipt = false
            lab.router.onChange = { [weak lab] in
                reload()
                guard let lab else { return }
                XCTAssertNil(lab.router.pairing, "Automatic enrollment requested another approval")
                if let receipt = lab.report?.enrollmentResult {
                    XCTAssertEqual(receipt, lab.expected)
                    receivedEnrollmentReceipt = receipt == lab.expected
                }
                if !lab.sentGrant || !receivedEnrollmentReceipt {
                    XCTAssertNil(lab.router.capture(lab.extraKey.hex))
                    XCTAssertTrue(lab.reservations.isEmpty)
                }
            }
            owner.startAutomaticEnrollment(lab.router, firstKeys: true, using: lab.installedWake)
            XCTAssertNil(lab.scheduledDelay)
            XCTAssertTrue(requests.isEmpty)
            lab.assertPrimaryOnly()
        }

        func form() throws -> (ChatPresentation.Page, NewAssistantModel) {
            let drawer = panel
            XCTAssertEqual(drawer.sections.count, 1)
            let section = try XCTUnwrap(drawer.sections.first)
            XCTAssertEqual(section.rows.map(\.target), [primary])
            let action = try XCTUnwrap(ui.drawerAction(section, in: store))
            XCTAssertTrue(ui.create(action, panel: drawer, in: store))
            let page = try XCTUnwrap(ui.page)
            guard case .creation(_, let model) = page.content else { throw TestFailure.injected }
            XCTAssertTrue(model.flow.link === owner.installed)
            return (page, model)
        }

        private func decode(_ request: ControlMessage) throws -> AssistantOperation {
            let device = try XCTUnwrap(lab.world.act(on: main) { peer, _ in peer.devices.first })
            XCTAssertEqual(device.key.hex, primary.pairing)
            return try AssistantOperation(request: request, assistant: initial.computer, pairing: device.pairingGeneration)
        }

        // The peer has one durable slot for one logical creation. Consult
        // the recorded operation before the now-obsolete roster precondition.
        private func answerCreate(_ request: ControlMessage, droppingReply: Bool) throws -> AssistantOperationResult {
            let operation = try decode(request)
            let directory = lab.directory
            let other = lab.peer
            let result: AssistantOperationResult
            if let bytes = commits.bytes(.app) {
                let saved = try LinkJSON.parse(bytes: bytes, maximumBytes: 65_535)
                guard saved.member("operation") == operation.json,
                      saved.member("directory") == directory.json,
                      let receipt = saved.member("receipt") else { throw TestFailure.injected }
                result = try AssistantOperationResult(json: receipt)
                XCTAssertTrue(result.matches(operation))
            } else {
                guard operation.matches(initial), operation.target == initial.entries[0].identity,
                      operation.action == .create(name: "Work", character: .ginger, choice: nil)
                else { throw TestFailure.injected }
                result = try AssistantOperationResult(for: operation, code: .applied, resolved: lab.target,
                                                      revision: directory.revision)
                let record = LinkJSON.object([.init("operation", operation.json), .init("receipt", result.json),
                                             .init("directory", directory.json)])
                try commits.save(.app, Array(record.encoded().utf8))
                lab.world.act(on: other) { peer, now in
                    XCTAssertFalse(peer.isRunning)
                    peer.echo = true
                    peer.start(now: now)
                }
            }
            try lab.world.act(on: main) { peer, now in
                peer.stateSections["assistants"] = .object([.init("computer", directory.json)])
                try peer.finishHeldOperation(request, result: result, omitReply: droppingReply, now: now)
                peer.answerRequests = true
            }
            XCTAssertEqual(commits.saves, 1)
            return result
        }

        private func recover(_ model: NewAssistantModel, first: ControlMessage,
                             displayed: NewAssistantModel.Apply) async throws -> ControlMessage {
            try await pump("acknowledged create without its numbered receipt") { lab.report?.retryable == true }
            XCTAssertEqual(model.state, .unconfirmed)
            XCTAssertNil(model.takeCompletion())
            XCTAssertNil(lab.report?.receipt)
            let front = try XCTUnwrap(lab.endpoints[.legacy]?.front)
            XCTAssertEqual(front.snapshot.storedThrough, 0)
            lab.world.setOffline(true)
            lab.world.dropConnections()
            try await pump("loss of main authority") { lab.report?.access == nil && front.snapshot.relaysUp == 0 }
            XCTAssertNil(model.button)
            XCTAssertNil(model.takeCompletion())
            lab.world.setOffline(false)
            lab.world.clock.advance(seconds: 6)
            await front.host.tick()
            lab.world.act(on: main) { $0.tick(now: $1) }
            try await pump("same pending operation over a new reading of the committed roster") {
                lab.report?.directory == lab.directory && lab.report?.refreshing == false &&
                    lab.report?.retryable == true && store.current?.state == .idle
            }
            XCTAssertEqual(lab.report?.pending?.json, displayed.operation.json)
            XCTAssertNil(lab.report?.receipt)
            XCTAssertNil(model.takeCompletion())
            XCTAssertNil(lab.scheduledDelay)
            XCTAssertEqual(store.target, primary)
            lab.assertPrimaryOnly()
            let retry = try XCTUnwrap(model.button)
            XCTAssertTrue(retry.retry)
            XCTAssertNotEqual(retry.access, displayed.access)
            XCTAssertEqual(retry.access.owner, displayed.access.owner)
            XCTAssertEqual(retry.operation.json, displayed.operation.json)
            lab.world.act(on: main) { peer, _ in peer.answerRequests = false }
            await model.apply(displayed)
            XCTAssertEqual(model.button, retry)
            await model.apply(retry)
            try await pump("retry of the original creation") { requests.count >= 2 && lab.report?.retryable == false }
            XCTAssertEqual(requests.count, 2)
            let second = try XCTUnwrap(requests.last)
            XCTAssertNotEqual(second.requestID, first.requestID)
            XCTAssertEqual(second.value("operation"), first.value("operation"))
            XCTAssertNil(model.takeCompletion())
            return second
        }

        private func submit() async throws -> (ChatPresentation.Page, NewAssistantModel, NewAssistantModel.Apply, ControlMessage) {
            let (page, model) = try form()
            XCTAssertEqual(model.state, .editing)
            XCTAssertEqual(model.inheritedModel, "Small")
            model.select(.ginger)
            model.rename("Work")
            let displayed = try XCTUnwrap(model.button)
            XCTAssertFalse(displayed.retry)
            lab.world.act(on: main) { peer, _ in peer.answerRequests = false }
            await model.apply(displayed)
            await model.apply(displayed)
            try await pump("displayed create on the encrypted main") { !requests.isEmpty && lab.report?.pending != nil }
            XCTAssertEqual(requests.count, 1)
            let first = try XCTUnwrap(requests.first)
            XCTAssertEqual(try decode(first).json, displayed.operation.json)
            XCTAssertEqual(lab.report?.pending?.json, displayed.operation.json)
            XCTAssertEqual(model.state, .waiting)
            XCTAssertNil(model.button)
            XCTAssertNil(model.takeCompletion())
            lab.assertPrimaryOnly()
            createAttempts = 1
            return (page, model, displayed, first)
        }

        /// The computer says three times in a row that something changed and
        /// answers nothing. `stays` looks at an open form in the meantime.
        /// Then its button is tapped, and the list comes: the same one as
        /// before, or `other`. The question for the AI choices stays open for
        /// good: the tap doesn't wait for it, and after five seconds nothing
        /// else does either.
        private func tapWhileAsked(_ stays: () -> Void, _ tap: @escaping @MainActor () async -> Void,
                                   answer other: ComputerDirectory?) async throws {
            let drawer = "\(panel)"
            var questions: Int {
                lab.world.act(on: main) { peer, _ in peer.requests.filter(AssistantDiscovery.wantsDirectory).count }
            }
            func ask() async throws {
                let count = questions, access = lab.report?.access
                lab.world.clock.advance(seconds: 2)
                try lab.world.act(on: main) { try $0.stateChanged(now: $1) }
                try await pump("one more question") { questions > count && lab.report?.access != access }
                XCTAssertNil(lab.report?.directory)
                XCTAssertNil(lab.report?.picker)
                XCTAssertEqual("\(panel)", drawer)
            }
            lab.world.act(on: main) { peer, _ in peer.answerRequests = false }
            for _ in 0..<3 {
                try await ask()
                stays()
            }
            tapping = Task { @MainActor [self] in
                await tap()
                tapping = nil
            }
            try await ask()
            XCTAssertNotNil(tapping)
            XCTAssertTrue(requests.isEmpty)
            lab.world.act(on: main) { peer, now in
                if let other { peer.stateSections["assistants"] = .object([.init("computer", other.json)]) }
                peer.answerHeldRequests(now: now) { !AssistantDiscovery.wantsPicker($0) }
            }
            try await pump("the answer and what came of the tap") {
                tapping == nil && lab.report?.directory == other ?? initial
            }
            XCTAssertEqual(lab.report?.refreshing, true)
            lab.world.clock.advance(seconds: 5)
            await lab.endpoints[.legacy]?.front.host.tick()
            try await pump("the form without an answer about the AI choices") { lab.report?.refreshing == false }
            XCTAssertNil(lab.report?.picker)
        }

        /// Exactly one request arrived. It is refused, so that nothing else follows.
        private func refuse(_ operation: AssistantOperation, _ code: AssistantOperationResult.Code = .nameTaken) async throws {
            try await pump("the request") { !requests.isEmpty }
            XCTAssertEqual(requests.count, 1)
            let request = try XCTUnwrap(requests.first)
            XCTAssertEqual(try decode(request).json, operation.json)
            let result = try AssistantOperationResult(for: operation, code: code)
            creationReceipt = result
            createAttempts = 1
            lab.world.clock.advance(seconds: 2)
            try lab.world.act(on: main) { peer, now in
                try peer.finishHeldOperation(request, result: result, now: now)
                peer.answerRequests = true
            }
            try await pump("the refusal") { lab.report?.receipt == result && lab.report?.refreshing == false }
        }

        /// Bree has another name now, given on the computer meanwhile.
        private func renamedMain(_ name: String) throws -> ComputerDirectory {
            try ComputerDirectory(computer: initial.computer, revision: initial.revision + 1, name: initial.name, reason: nil,
                                  entries: [.init(identity: initial.entries[0].identity, character: .bree, name: name, state: .free)])
        }

        func createWhileAsked(changed: Bool) async throws {
            let (_, model) = try form()
            model.select(.ginger)
            model.rename("Work")
            let button = try XCTUnwrap(model.button)
            try await tapWhileAsked({
                model.refresh()
                XCTAssertEqual(model.state, .editing)
                XCTAssertFalse(model.paused)
                XCTAssertEqual(model.name, "Work")
                XCTAssertEqual(model.character, .ginger)
                XCTAssertEqual(model.inheritedModel, "Small")
                XCTAssertEqual(model.button, button)
            }, { await model.apply(button) }, answer: changed ? renamedMain("Work") : nil)
            XCTAssertEqual(model.name, "Work")
            XCTAssertEqual(model.character, .ginger)
            XCTAssertEqual(model.outdated, changed)
            guard changed else {
                try await refuse(button.operation)
                return XCTAssertEqual(model.state, .rejected(.nameTaken))
            }
            XCTAssertTrue(requests.isEmpty)
            XCTAssertEqual(model.state, .editing)
            XCTAssertNil(model.button)
            XCTAssertNotNil(model.nameProblem)
            model.rename("Studio")
            XCTAssertFalse(model.outdated)
            XCTAssertEqual(model.button?.operation.revision, initial.revision + 1)
        }

        private final class NoCheck: AssistantOwnerCheck {
            func evaluate(deleting name: String, _ completion: @escaping @MainActor @Sendable (Bool) -> Void) { XCTFail("Asked for the owner") }
            func cancel() {}
        }

        func renameWhileAsked(changed: Bool) async throws {
            let flow = AssistantSettingsFlow(store: store) { NoCheck() }
            let scope = try XCTUnwrap(AssistantSettingsScope(from: ChatOrigin(store), in: store))
            let page = try XCTUnwrap(flow.prepare(scope))
            page.rename("Studio")
            page.select(.tofu)
            let button = try XCTUnwrap(page.applyButton)
            try await tapWhileAsked({
                page.reconcile()
                XCTAssertEqual(page.state, .editing)
                XCTAssertEqual(page.name, "Studio")
                XCTAssertEqual(page.character, .tofu)
                XCTAssertEqual(page.applyButton, button)
            }, { await page.apply(button) }, answer: changed ? renamedMain("Office") : nil)
            XCTAssertEqual(page.name, "Studio")
            XCTAssertEqual(page.character, .tofu)
            XCTAssertEqual(page.outdated, changed)
            guard changed else {
                try await refuse(button.operation)
                return XCTAssertEqual(page.state, .rejected(.nameTaken))
            }
            XCTAssertTrue(requests.isEmpty)
            page.reconcile()
            XCTAssertEqual(page.state, .editing)
            XCTAssertEqual(page.applyButton?.operation.revision, initial.revision + 1)
        }

        private final class OwnerCheck: AssistantOwnerCheck {
            var answer: (@MainActor @Sendable (Bool) -> Void)?
            func evaluate(deleting name: String, _ completion: @escaping @MainActor @Sendable (Bool) -> Void) { answer = completion }
            func cancel() {}
        }

        /// Work is deleted from this phone. The system asks who is holding it
        /// and makes the app inactive meanwhile. `broken`: the connection
        /// breaks during the question.
        func deleteAfterTheOwnerCheck(broken: Bool) async throws {
            let directory = lab.directory
            lab.world.clock.advance(seconds: 2)
            try lab.world.act(on: main) { peer, now in
                peer.stateSections["assistants"] = .object([.init("computer", directory.json)])
                try peer.stateChanged(now: now)
            }
            try await pump("the list with Work") { lab.report?.directory == directory && lab.report?.refreshing == false }
            let check = OwnerCheck()
            let flow = AssistantSettingsFlow(store: store) { check }
            let member = try XCTUnwrap(panel.sections.first?.rows.last?.member)
            let scope = try XCTUnwrap(AssistantSettingsScope(member, from: ChatOrigin(store), in: store))
            let page = try XCTUnwrap(flow.prepare(scope))
            page.reviewDeletion(try XCTUnwrap(page.reviewButton))
            page.authenticate(try XCTUnwrap(page.verificationButton))
            page.activityChanged(active: false, background: false)
            let answer = try XCTUnwrap(check.answer)
            let host = try XCTUnwrap(lab.endpoints[.legacy]).front.host
            let sessions = await host.snapshot().sessions
            if broken {
                lab.world.setOffline(true)
                lab.world.dropConnections()
                try await pump("the broken connection") { lab.report?.access == nil }
                page.reconcile()
                lab.world.setOffline(false)
                lab.world.clock.advance(seconds: 6)
            }
            // The answer, and what the app does as soon as it is active again.
            answer(true)
            await host.foreground()
            page.activityChanged(active: true, background: false)
            if broken {
                lab.world.act(on: main) { $0.tick(now: $1) }
                try await pump("the same list over a new connection") {
                    lab.report?.directory == directory && lab.report?.refreshing == false
                }
                page.reconcile()
                XCTAssertEqual(page.state, .editing)
                XCTAssertTrue(page.outdated, "the page doesn't say that nothing was sent")
                XCTAssertNil(page.applyButton, "an owner check from before the connection broke still counts")
                XCTAssertNotNil(page.reviewButton)
                return XCTAssertTrue(requests.isEmpty)
            }
            // Whatever the return set off has arrived when this message has.
            try lab.world.act(on: main) { peer, now in try peer.post("later", now: now) }
            try await pump("a message after the return") { store.messages.map(\.text) == ["later"] }
            page.reconcile()
            XCTAssertEqual(page.state, .confirmed)
            XCTAssertFalse(page.outdated)
            let after = await host.snapshot().sessions
            XCTAssertEqual(after, sessions, "the system's question cost a new session")
            lab.world.act(on: main) { peer, _ in peer.answerRequests = false }
            let button = try XCTUnwrap(page.applyButton)
            XCTAssertEqual(button.operation.action, .delete(confirmedName: "Work"))
            await page.apply(button)
            try await refuse(button.operation, .stopFailed)
            XCTAssertEqual(page.state, .rejected(.stopFailed))
        }

        func reject() async throws {
            let (_, model, displayed, request) = try await submit()
            let rejection = try AssistantOperationResult(for: decode(request), code: .nameTaken)
            creationReceipt = rejection
            lab.world.clock.advance(seconds: 2)
            try lab.world.act(on: main) { peer, now in
                try peer.finishHeldOperation(request, result: rejection, now: now)
                peer.answerRequests = true
            }
            try await pump("rejected creation and unchanged roster") {
                lab.report?.receipt == rejection && lab.report?.directory == initial && lab.report?.refreshing == false
            }
            XCTAssertEqual(model.state, .rejected(.nameTaken))
            XCTAssertNil(model.takeCompletion())
            XCTAssertNil(model.button)
            await model.apply(displayed)
            XCTAssertNil(lab.report?.pending)
            XCTAssertNil(lab.scheduledDelay)
            XCTAssertFalse(ui.hasHandoff)
            XCTAssertEqual(store.target, primary)
            XCTAssertFalse(lab.world.act(on: lab.peer) { peer, _ in peer.isRunning })
            lab.assertPrimaryOnly()
        }

        func create(dropReply: Bool = false) async throws -> CreatedAssistant {
            let (page, model, displayed, first) = try await submit()
            // Allow the receipt-triggered discovery through the rate limit.
            lab.world.clock.advance(seconds: 2)
            let applied = try answerCreate(first, droppingReply: dropReply)
            creationReceipt = applied
            if dropReply {
                let retry = try await recover(model, first: first, displayed: displayed)
                createAttempts += 1
                lab.world.clock.advance(seconds: 2)
                let replay = try answerCreate(retry, droppingReply: false)
                XCTAssertEqual(replay, applied)
            }
            try await pump("creation receipt, unkeyed row and automatic wake") {
                lab.report?.receipt == applied && lab.report?.directory == lab.directory &&
                    lab.report?.refreshing == false && lab.scheduledDelay == 0
            }
            XCTAssertNil(lab.report?.pending)
            XCTAssertNil(lab.report?.enrollmentResult)
            XCTAssertEqual(lab.endpoints[.legacy]?.front.snapshot.storedThrough, 1)
            XCTAssertEqual(model.state, .created)
            let result = try XCTUnwrap(model.takeCompletion())
            XCTAssertEqual(result.operationID, displayed.operation.operationID)
            XCTAssertEqual(result.identity, lab.target)
            XCTAssertEqual(result.revision, lab.directory.revision)
            XCTAssertNil(model.takeCompletion())
            ui.created(result, from: page, in: store)
            ui.didDismiss(in: store)
            XCTAssertEqual(requests.count, createAttempts)
            try await assertWaiting()
            return result
        }

        func assertWaiting() async throws {
            await ui.advance(in: store)
            XCTAssertEqual(ui.awaitingChat, try XCTUnwrap(creationReceipt).operationID)
            XCTAssertEqual(store.target, primary)
            XCTAssertNil(store.captureChat(lab.extraKey.hex))
            let section = try XCTUnwrap(panel.sections.first)
            XCTAssertEqual(section.rows.count, 2)
            XCTAssertNil(section.rows.last?.target)
            XCTAssertEqual(lab.report?.receipt, creationReceipt)
            XCTAssertTrue(store.messages.isEmpty)
            lab.assertPrimaryOnly()
        }

        func enrollment() async throws -> Reply {
            lab.world.act(on: main) { peer, _ in peer.answerRequests = false }
            try lab.fire(after: 0)
            try await pump("automatic enrollment after create") {
                lab.turn == nil || (requests.count > createAttempts && lab.report?.enrolling == lab.target)
            }
            XCTAssertNotNil(lab.turn)
            XCTAssertEqual(requests.count, createAttempts + 1)
            let request = try XCTUnwrap(requests.last)
            let operation = try decode(request)
            XCTAssertEqual(operation.action.kind, .enroll)
            XCTAssertNotEqual(operation.operationID, creationReceipt?.operationID)
            XCTAssertEqual(operation.target, lab.target)
            XCTAssertEqual(operation.revision, lab.directory.revision)
            let result = try AssistantOperationResult(for: operation, code: .applied,
                resolved: lab.resolved.entries[1].identity, revision: lab.directory.revision)
            lab.expected = result
            let device = try XCTUnwrap(lab.world.act(on: main) { peer, _ in peer.devices.first })
            let association = try LinkAssociation(request: request, result: result, main: device)
            XCTAssertEqual(association.mainPairing, lab.report?.access?.owner.pairing)
            let other = lab.peer
            let offer = try lab.world.act(on: main) { peer, now in
                try other.delegatedOffer(association, main: peer, now: now)
            }
            lab.secret = LinkBase64URL.encode(offer.secret)
            let grant = try AssistantEnrollment.grant(for: request, result: result, offer: offer, now: lab.world.clock.current)
            try await assertWaiting()
            return Reply(request: request, result: result, association: association, grant: grant)
        }

        func receipt(_ reply: Reply) throws {
            try lab.world.act(on: main) { peer, now in
                try peer.finishHeldOperation(reply.request, result: reply.result, now: now)
                peer.answerRequests = true
            }
        }

        func grant(_ reply: Reply, barrier: String? = nil) throws {
            lab.sentGrant = true
            try lab.world.act(on: main) { peer, now in
                try peer.deliverOperationControl(reply.grant, to: reply.association.mainPhone, now: now)
                if let barrier { try peer.post(barrier, now: now) }
            }
        }

        func join() async throws -> AssistantTarget {
            let reply = try await enrollment()
            let access = try XCTUnwrap(lab.report?.access)
            try receipt(reply)
            try await pump("numbered enrollment receipt without the grant") {
                lab.report?.enrollmentResult == reply.result && lab.endpoints[.legacy]?.front.snapshot.storedThrough == 2
            }
            XCTAssertNotNil(lab.turn)
            try await assertWaiting()
            lab.world.clock.advance(seconds: 2)
            let json = lab.resolved.json
            lab.world.act(on: main) { peer, _ in peer.stateSections["assistants"] = .object([.init("computer", json)]) }
            try grant(reply)
            try await pump("both halves accepted and the same revision rediscovered with the proven key") {
                lab.turn == nil && lab.report?.directory == lab.resolved && lab.report?.access != access &&
                    lab.report?.refreshing == false
            }
            let key = lab.extraKey
            let extra = try XCTUnwrap(lab.endpoints[.additional(key)])
            try await pump("authenticated additional chat") {
                extra.enrollmentLive && lab.router.assistantOperations(for: key.hex)?.refreshing == false &&
                    store.assistants.first(where: { $0.id == key.hex })?.state == .idle
            }
            let destination = try XCTUnwrap(store.captureChat(key.hex))
            XCTAssertEqual(store.target, primary)
            XCTAssertNotEqual(destination.chat, primary.chat)
            XCTAssertEqual(destination.pairing, reply.association.device.hex)
            XCTAssertEqual(store.aiReport(for: destination)?.access?.owner.scope, extra.front.scope)
            XCTAssertEqual(lab.report?.access?.owner, access.owner)
            XCTAssertEqual(lab.report?.receipt, creationReceipt)
            XCTAssertEqual(lab.world.act(on: lab.peer) { peer, _ in peer.devices.map(\.association) }, [reply.association])
            XCTAssertEqual(lab.world.act(on: main) { peer, _ in peer.paired.map(\.key) }, [reply.association.mainPhone])
            XCTAssertEqual(lab.world.act(on: lab.peer) { peer, _ in peer.paired.map(\.key) }, [reply.association.device])
            XCTAssertEqual(extra.keys.current?.publicKey, reply.association.device)
            XCTAssertEqual(extra.keys.saves, 1)
            XCTAssertEqual(extra.scans, 0)
            XCTAssertEqual(lab.reservations, [key])
            XCTAssertEqual(lab.slots, [.legacy, .additional(key)])
            XCTAssertEqual(lab.opened, lab.slots)
            XCTAssertEqual(panel.sections.count, 1)
            XCTAssertEqual(panel.sections.first?.rows.map(\.target), [primary, destination])
            XCTAssertNil(lab.scheduledDelay)
            return destination
        }

        func openAndExchange() async throws {
            let destination = try await join()
            let slot = LinkSlot.additional(lab.extraKey)
            await ui.advance(in: store)
            XCTAssertFalse(ui.hasHandoff)
            XCTAssertEqual(store.target, destination)
            XCTAssertEqual(chats[slot]?.reads, [destination.assistant])
            XCTAssertTrue(store.messages.isEmpty)
            store.send(Draft(text: "created-only"))
            XCTAssertTrue(store.selectChat(primary))
            // A second presentation pass cannot pull focus back to Work.
            await ui.advance(in: store)
            XCTAssertEqual(store.target, primary)
            store.send(Draft(text: "original-only"))
            let original = try XCTUnwrap(lab.endpoints[.legacy])
            let extra = try XCTUnwrap(lab.endpoints[slot])
            try await pump("independent echoes and stream acknowledgements") {
                original.front.snapshot.storedThrough == 3 && extra.front.snapshot.storedThrough == 1 &&
                    original.front.rows.first?.state == .accepted && extra.front.rows.first?.state == .accepted &&
                    lab.world.act(on: main) { peer, _ in peer.devices.first?.acknowledged == 3 } &&
                    lab.world.act(on: lab.peer) { peer, _ in peer.devices.first?.acknowledged == 1 }
            }
            XCTAssertTrue(lab.world.act(on: main) { peer, _ in peer.texts == ["original-only"] })
            XCTAssertTrue(lab.world.act(on: lab.peer) { peer, _ in peer.texts == ["created-only"] })
            XCTAssertEqual(store.target, primary)
            XCTAssertTrue(store.messages.map(\.text) == ["original-only", "Echo: original-only"])
            XCTAssertTrue(store.messages.allSatisfy { $0.chatTarget == primary })
            XCTAssertTrue(store.selectChat(destination))
            XCTAssertTrue(store.messages.map(\.text) == ["created-only", "Echo: created-only"])
            XCTAssertTrue(store.messages.allSatisfy { $0.chatTarget == destination })
            for endpoint in [original, extra] {
                XCTAssertTrue(endpoint.front.rows.allSatisfy { $0.scope == endpoint.front.scope && $0.kind == .text })
            }
        }

        func replaceBeforeSelection(_ result: CreatedAssistant) async throws {
            let destination = try await join()
            // Even a routable key and the same profile, name and character
            // cannot authorize a different generation to take focus.
            let old = lab.resolved.entries[1]
            let replacement = try AssistantIdentity(id: old.identity.id, generation: "later", key: lab.extraKey)
            let changed = try ComputerDirectory(computer: initial.computer, revision: lab.resolved.revision + 1,
                name: initial.name, reason: nil, entries: [initial.entries[0],
                    .init(identity: replacement, character: old.character, name: old.name, state: old.state)])
            lab.world.clock.advance(seconds: 2)
            try lab.world.act(on: main) { peer, now in
                peer.stateSections["assistants"] = .object([.init("computer", changed.json)])
                try peer.stateChanged(now: now)
            }
            try await pump("new generation before deferred selection") {
                lab.report?.directory == changed && lab.report?.refreshing == false
            }
            XCTAssertEqual(store.captureChat(lab.extraKey.hex), destination)
            XCTAssertEqual(ui.awaitingChat, result.operationID)
            await ui.advance(in: store)
            XCTAssertFalse(ui.hasHandoff)
            let progress = await result.advance()
            XCTAssertEqual(progress, .stale)
            XCTAssertEqual(store.target, primary)
            XCTAssertTrue(chats[.additional(lab.extraKey)]?.reads.isEmpty == true)
        }

        // Both phones have the main-only roster before the form is opened.
        // A dropped create reply disconnects both phones. The original
        // recovery drives only the creator's host, so resume this one too.
        func catchUp(with creator: Creation, dropReply: Bool) async throws {
            let selection = store.selection
            let reload = try XCTUnwrap(lab.router.onChange)
            lab.router.onChange = { [weak self] in
                reload()
                guard let self else { return }
                XCTAssertTrue(store.selection == selection && store.target == primary)
                XCTAssertTrue(store.scannerConsent?.active == nil)
            }
            let devices = lab.world.act(on: main) { peer, _ in peer.devices }
            XCTAssertEqual(devices.count, 2)
            XCTAssertTrue(devices.first?.key.hex == creator.primary.pairing && devices.last?.key.hex == primary.pairing)
            XCTAssertTrue(creator.primary.pairing != primary.pairing)
            XCTAssertTrue(creator.lab.report?.directory == initial && lab.report?.directory == initial)
            let original = try XCTUnwrap(lab.report?.access)
            let created = try await creator.create(dropReply: dropReply)
            let access = creator.lab.report?.access
            if dropReply {
                let front = try XCTUnwrap(lab.endpoints[.legacy]?.front)
                try await pump("second phone offline") {
                    lab.report?.access == nil && front.snapshot.relaysUp == 0
                }
                lab.world.clock.advance(seconds: 6)
                await front.host.tick()
                lab.world.act(on: main) { $0.tick(now: $1) }
            } else {
                lab.world.clock.advance(seconds: 2)
                try lab.world.act(on: main) { try $0.stateChanged(now: $1) }
            }
            try await pump("both schedulers see the committed row") {
                creator.lab.hop.deliverBatch()
                return (dropReply || creator.lab.report?.access != access) &&
                    creator.lab.report?.refreshing == false && creator.lab.scheduledDelay == 0 &&
                    lab.report?.directory == lab.directory && lab.report?.refreshing == false && lab.scheduledDelay == 0
            }
            XCTAssertTrue(lab.report?.access?.owner == original.owner && lab.report?.access != original)
            XCTAssertTrue(lab.target == created.identity && lab.directory.revision == created.revision)
            XCTAssertTrue(lab.report?.pending == nil && lab.report?.receipt == nil && !ui.hasHandoff)
            XCTAssertEqual(creator.commits.saves, 1)
            XCTAssertEqual(commits.saves, 0)
            lab.assertPrimaryOnly()
        }

        func secondRequest(alongside first: Reply) async throws -> (ControlMessage, LinkDevice) {
            let count = requests.count
            lab.world.act(on: main) { peer, _ in peer.answerRequests = false }
            try lab.fire(after: 0)
            try await pump("second phone's automatic request") {
                lab.turn == nil || (requests.count > count && lab.report?.enrolling == lab.target)
            }
            XCTAssertNotNil(lab.turn)
            XCTAssertEqual(requests.count, count + 1)
            let request = try XCTUnwrap(requests.last)
            // Bind the reply to the signer PeerCore authenticated, even
            // though both requests name the exact same directory row.
            let device = try XCTUnwrap(lab.world.act(on: main) { peer, _ -> LinkDevice? in
                let item = peer.heldRequests.first { $0.itemID == request.requestID }
                return peer.devices.first { $0.key == item?.device }
            })
            XCTAssertTrue(device.key.hex == primary.pairing && device.key != first.association.mainPhone)
            XCTAssertTrue(device.pairingGeneration == lab.report?.access?.owner.pairing)
            XCTAssertNotEqual(device.pairingGeneration, first.association.mainPairing)
            XCTAssertTrue(request.requestID != first.request.requestID)
            XCTAssertEqual(lab.endpoints[.legacy]?.front.snapshot.storedThrough, 0)
            XCTAssertTrue(lab.report?.enrollmentResult == nil && lab.report?.receipt == nil)
            lab.assertPrimaryOnly()
            return (request, device)
        }

        func rejectForeignReply(_ first: Reply, device: LinkDevice) async throws {
            // The grant is still live for A. Main must refuse it on B's
            // epoch. A numbered reply can reach B, but cannot settle B.
            try lab.world.act(on: main) { peer, now in
                do {
                    try peer.deliverOperationControl(first.grant, to: device.key, now: now)
                    XCTFail("Foreign grant was sent")
                } catch LinkFailure.transport {}
                let late = try first.result.reply(to: first.request)
                try peer.deliverOperationControl(late, to: device.key, now: now)
            }
            try await pump("foreign receipt consumed without settlement") {
                lab.endpoints[.legacy]?.front.snapshot.storedThrough == 1
            }
            XCTAssertTrue(lab.report?.enrollmentResult == nil && lab.report?.receipt == nil)
            XCTAssertTrue(lab.report?.enrolling == lab.target && lab.turn != nil)
            XCTAssertTrue(store.messages.isEmpty)
            lab.assertPrimaryOnly()
        }

        func joinPhone(_ reply: Reply) async throws -> AssistantTarget {
            let resolved = lab.resolved
            lab.world.clock.advance(seconds: 2)
            lab.world.act(on: main) { peer, _ in
                peer.stateSections["assistants"] = .object([.init("computer", resolved.json)])
                peer.answerRequests = true
            }
            try grant(reply)
            let slot = LinkSlot.additional(lab.extraKey)
            try await pump("authenticated Work and resolved roster") {
                lab.turn == nil && lab.report?.directory == resolved && lab.report?.refreshing == false &&
                    lab.endpoints[slot]?.enrollmentLive == true &&
                    lab.router.assistantOperations(for: lab.extraKey.hex)?.refreshing == false &&
                    store.assistants.first(where: { $0.id == lab.extraKey.hex })?.state == .idle
            }
            let target = try XCTUnwrap(store.captureChat(lab.extraKey.hex))
            XCTAssertTrue(target.pairing == reply.association.device.hex)
            XCTAssertTrue(panel.sections.count == 1 && panel.sections.first?.rows.map(\.target) == [primary, target])
            XCTAssertTrue(lab.reservations == [lab.extraKey] && lab.opened == [.legacy, slot])
            XCTAssertTrue(lab.approvals == [initial.computer] && lab.endpoints[.legacy]?.scans == 1)
            XCTAssertTrue(lab.endpoints[slot]?.scans == 0 && lab.endpoints[slot]?.keys.saves == 1)
            XCTAssertTrue(lab.endpoints[slot]?.keys.current?.publicKey == reply.association.device)
            XCTAssertNil(lab.scheduledDelay)
            await ui.advance(in: store)
            return target
        }

        func secondReply(_ request: ControlMessage, device: LinkDevice, after first: Reply,
                         creator: Creation) async throws -> Reply {
            let operation = try AssistantOperation(request: request, assistant: initial.computer, pairing: device.pairingGeneration)
            XCTAssertTrue(operation.matches(lab.directory) && operation.target == lab.target)
            XCTAssertTrue(operation.operationID != first.result.operationID)
            let result = try AssistantOperationResult(for: operation, code: .applied,
                resolved: lab.resolved.entries[1].identity, revision: lab.directory.revision)
            let association = try LinkAssociation(request: request, result: result, main: device)
            XCTAssertTrue(association.target == first.association.target && association.computer == first.association.computer)
            XCTAssertEqual(Set([association.mainPhone, association.device,
                                first.association.mainPhone, first.association.device]).count, 4)
            let work = lab.peer
            let original = try XCTUnwrap(creator.lab.endpoints[.additional(lab.extraKey)])
            let access = try XCTUnwrap(original.front.remote?.operations.access)
            lab.world.clock.advance(seconds: 6) // Past hello and discovery throttles.
            let offer = try lab.world.act(on: main) { peer, now in
                // PeerCore installs delegation only on a fresh machine.
                // Restart the same peer over its original memory storage.
                // Reinstalling authority must recover A's actual pairing.
                XCTAssertTrue(work.devices.map(\.association) == [first.association])
                work.stop()
                work.start(now: now)
                let offer = try work.delegatedOffer(association, main: peer, now: now)
                XCTAssertTrue(work.devices.map(\.association) == [first.association])
                return offer
            }
            try await creator.pump("creator reconciled with the restarted Work peer") {
                guard let report = original.front.remote?.operations else { return false }
                return original.enrollmentLive && !report.refreshing &&
                    report.access?.owner == access.owner && report.access != access
            }
            lab.expected = result
            lab.secret = LinkBase64URL.encode(offer.secret)
            guard let previous = creator.lab.secret, previous != lab.secret else {
                XCTFail("Expected independent offers")
                throw TestFailure.injected
            }
            let grant = try AssistantEnrollment.grant(for: request, result: result, offer: offer, now: lab.world.clock.current)
            return Reply(request: request, result: result, association: association, grant: grant)
        }

        func exchangeFromSecondPhone(_ target: AssistantTarget, with creator: Creation,
                                     first: LinkAssociation, second: LinkAssociation) async throws {
            let slot = LinkSlot.additional(lab.extraKey)
            let extra = try XCTUnwrap(lab.endpoints[slot])
            let original = try XCTUnwrap(creator.lab.endpoints[slot])
            let foreign = try XCTUnwrap(creator.store.captureChat(lab.extraKey.hex))
            XCTAssertTrue(creator.store.target == foreign && foreign.chat != target.chat)
            XCTAssertTrue(store.target == primary && chats[slot]?.reads.isEmpty == true)
            XCTAssertFalse(store.send(Draft(text: "wrong-phone"), to: foreign))
            lab.world.act(on: lab.peer) { work, _ in
                XCTAssertTrue(work.devices.map(\.association) == [first, second])
                XCTAssertTrue(work.paired.map(\.key) == [first.device, second.device])
                work.onEvent = { @Sendable event, fields in
                    if event == "text" {
                        XCTAssertTrue(fields.first { $0.0 == "device" }?.1 == second.device.hex)
                    }
                }
            }
            // A captured route can send without navigation. PeerCore echoes
            // to every member, so A should see the reply but no local send.
            XCTAssertTrue(store.send(Draft(text: "second-work"), to: target))
            try await pump("Work accepted B's send and both phones acknowledged its echo") {
                creator.lab.hop.deliverBatch()
                return extra.front.rows.first?.state == .accepted && extra.front.rows.count == 2 &&
                    original.enrollmentLive && original.front.rows.count == 1 &&
                    lab.world.act(on: lab.peer) { work, _ in work.devices.map(\.acknowledged) == [1, 1] }
            }
            let sent = try XCTUnwrap(extra.front.rows.first)
            XCTAssertTrue(sent.direction == .outgoing && sent.scope.device == second.device.hex)
            XCTAssertTrue(lab.world.act(on: lab.peer) { work, _ in
                work.texts == ["second-work"] && work.textIDs == [sent.itemID]
            })
            XCTAssertTrue(extra.front.rows.map(\.text) == ["second-work", "Echo: second-work"])
            XCTAssertTrue(creator.store.messages.map(\.text) == ["Echo: second-work"])
            XCTAssertTrue(store.messages.isEmpty && lab.world.act(on: main) { peer, _ in peer.texts.isEmpty })
            store.send(Draft(text: "second-main"))
            try await pump("ordinary send still reaches the selected main") {
                store.messages.map(\.text) == ["second-main", "Echo: second-main"] &&
                    lab.endpoints[.legacy]?.front.rows.first?.state == .accepted
            }
            XCTAssertTrue(lab.world.act(on: main) { peer, _ in peer.texts == ["second-main"] && peer.paired.count == 2 })
            XCTAssertTrue(lab.world.act(on: lab.peer) { work, _ in work.texts == ["second-work"] })
            XCTAssertTrue(store.target == primary && store.messages.allSatisfy { $0.chatTarget == primary })
            XCTAssertTrue(chats[.legacy]?.reads == [lab.mainID] && chats[slot]?.reads.isEmpty == true)
            XCTAssertTrue(lab.report?.receipt == nil && creator.lab.report?.receipt == creator.creationReceipt)
            XCTAssertEqual(requests.count, creator.createAttempts + 2)
        }

        func stopBoth(with creator: Creation) async throws {
            let work = lab.peer
            defer {
                lab.world.act(on: main) { peer, _ in work.stop(); peer.stop() }
                lab.world.settle()
                XCTAssertEqual(lab.world.connections, 0)
            }
            for phone in [creator.lab, lab] {
                phone.router?.onChange = nil
                phone.router?.background()
                phone.turn?.cancel()
                for endpoint in phone.endpoints.values { endpoint.front.onHost { host in await host.stop() } }
            }
            try await lab.wait("both phones stopped") {
                creator.lab.hop.deliverBatch()
                return [creator.lab, lab].allSatisfy { phone in
                    phone.turn == nil && phone.endpoints.values.allSatisfy { $0.front.ended }
                }
            }
        }

        func stop() async throws {
            let lab = self.lab
            let other = lab.peer
            defer {
                lab.world.act(on: main) { peer, _ in other.stop(); peer.stop() }
                lab.world.settle()
                XCTAssertEqual(lab.world.connections, 0)
            }
            let owners = lab.endpoints.compactMapValues { $0.front.remote?.operations.access?.owner }
            lab.router?.onChange = nil
            lab.router?.background()
            lab.turn?.cancel()
            for endpoint in lab.endpoints.values { endpoint.front.onHost { host in await host.stop() } }
            try await lab.wait("creation hosts and automatic enrollment stopped") {
                lab.turn == nil && lab.endpoints.values.allSatisfy { $0.front.ended }
            }
            XCTAssertNil(lab.scheduledDelay)
            XCTAssertEqual(lab.approvals, [initial.computer])
            XCTAssertEqual(lab.endpoints[.legacy]?.scans, 1)
            XCTAssertEqual(lab.endpoints[.legacy]?.keys.saves, 1)
            XCTAssertEqual(commits.saves, creationReceipt?.code == .applied ? 1 : 0)
            XCTAssertEqual(requests.count, createAttempts + (lab.expected == nil ? 0 : 1))
            XCTAssertFalse(lab.world.act(on: other) { peer, _ in peer.requests.contains { $0.has("operation") } })
            XCTAssertEqual(owners.count, lab.endpoints.count)
            // Unlike the pre-existing-roster controls, the main journal
            // must retain the public creation receipt across the join.
            for (slot, owner) in owners {
                let endpoint = try XCTUnwrap(lab.endpoints[slot])
                let journal = try endpoint.chat.assistantJournal(owner)
                XCTAssertEqual(journal.receipt, slot == .legacy ? creationReceipt : nil)
                XCTAssertNil(journal.pending)
                XCTAssertTrue(journal.attempts.isEmpty)
                XCTAssertEqual(journal.computer, initial.computer)
                XCTAssertEqual(journal.identity, lab.resolved.entries[slot == .legacy ? 0 : 1].identity)
                let foreign = slot == .legacy ? lab.extraKey.hex : lab.mainID
                guard case .value(let rows) = endpoint.chat.rows(of: foreign) else { throw TestFailure.injected }
                XCTAssertTrue(rows.isEmpty)
                if let secret = lab.secret {
                    let bytes = try XCTUnwrap(endpoint.disk.bytes(.app))
                    XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(secret))
                    XCTAssertFalse(try journal.encoded().contains(secret))
                }
            }
        }
    }
}

extension PeerRouterTests {
    @MainActor
    private func creation(picker: Bool = true) async throws -> PeerRouterLab.Creation {
        let exchange = try PeerRouterLab.Creation()
        addTeardownBlock { try await exchange.stop() }
        try await exchange.install(picker: picker)
        return exchange
    }

    @MainActor
    func testCreateJoinedOpensOnlyAfterMatchingReceiptAndGrant() async throws {
        let exchange = try await creation()
        _ = try await exchange.create()
        try await exchange.openAndExchange()
    }

    @MainActor
    func testCreateJoinedLostReplyReconcilesOneCreationAfterReconnect() async throws {
        let exchange = try await creation()
        _ = try await exchange.create(dropReply: true)
        try await exchange.openAndExchange()
    }

    @MainActor
    func testCreateJoinedRejectedCreateCannotStartEnrollment() async throws {
        let exchange = try await creation()
        try await exchange.reject()
    }

    @MainActor
    func testAFormStaysWhileTheComputerIsAskedAgainAndSendsOnceAfterTheAnswer() async throws {
        try await creation().createWhileAsked(changed: false)
        try await creation().renameWhileAsked(changed: false)
    }

    @MainActor
    func testAFormTappedWhileTheComputerIsAskedAgainSendsNothingOnAnotherList() async throws {
        try await creation().createWhileAsked(changed: true)
        try await creation().renameWhileAsked(changed: true)
    }

    /// With the app's real connection: the system's question must not cost the
    /// confirmation it is asked for.
    @MainActor
    func testAnOwnerCheckKeepsTheConnectionAndItsConfirmation() async throws {
        try await creation().deleteAfterTheOwnerCheck(broken: false)
    }

    @MainActor
    func testAConnectionThatBreaksDuringTheOwnerCheckTakesItBackAndSaysSo() async throws {
        try await creation().deleteAfterTheOwnerCheck(broken: true)
    }

    @MainActor
    func testCreateJoinedGrantAloneAndReceiptAfterCancellationCannotOpenChat() async throws {
        let exchange = try await creation()
        _ = try await exchange.create()
        let reply = try await exchange.enrollment()
        let lab = exchange.lab
        try exchange.grant(reply, barrier: "after-grant")
        try await exchange.pump("main message beyond the unnumbered grant") {
            exchange.store.messages.map(\.text) == ["after-grant"]
        }
        XCTAssertEqual(lab.report?.enrolling, lab.target)
        XCTAssertNil(lab.report?.enrollmentResult)
        await exchange.ui.advance(in: exchange.store)
        XCTAssertEqual(exchange.store.target, exchange.primary)
        XCTAssertNotNil(exchange.ui.awaitingChat)
        lab.assertPrimaryOnly()
        try await lab.cancel()
        try exchange.receipt(reply)
        try await exchange.pump("late receipt after cancellation") {
            lab.endpoints[.legacy]?.front.snapshot.storedThrough == 3
        }
        await exchange.ui.advance(in: exchange.store)
        XCTAssertNil(lab.report?.enrollmentResult)
        XCTAssertEqual(exchange.store.target, exchange.primary)
        XCTAssertNil(exchange.store.captureChat(lab.extraKey.hex))
        lab.assertPrimaryOnly()
    }

    @MainActor
    func testCreateJoinedReplacementGenerationCannotTakePendingSelection() async throws {
        let exchange = try await creation()
        let result = try await exchange.create()
        try await exchange.replaceBeforeSelection(result)
    }

    @MainActor
    func testCreateJoinedMissingPickerKeepsMainChatWithoutSubmitting() async throws {
        let exchange = try await creation(picker: false)
        let (page, model) = try exchange.form()
        // The form stays open: the AI settings can still arrive.
        XCTAssertEqual(model.state, .loading)
        XCTAssertNil(model.button)
        XCTAssertNil(model.takeCompletion())
        exchange.ui.dismiss(page)
        exchange.ui.didDismiss(in: exchange.store)
        exchange.store.send(Draft(text: "original-still-live"))
        try await exchange.pump("main echo without picker support") {
            exchange.store.messages.map(\.text) == ["original-still-live", "Echo: original-still-live"]
        }
        XCTAssertEqual(exchange.store.target, exchange.primary)
        XCTAssertTrue(exchange.requests.isEmpty)
        exchange.lab.assertPrimaryOnly()
    }
}

extension PeerRouterTests {
    @MainActor
    private func secondPhoneExchange(dropReply: Bool, misdeliver: Bool) async throws {
        let creator = try PeerRouterLab.Creation()
        let second = try PeerRouterLab.Creation(sharing: creator)
        addTeardownBlock { try await second.stopBoth(with: creator) }
        try await creator.install(picker: true)
        try await second.install(picker: true)
        try await second.catchUp(with: creator, dropReply: dropReply)

        let first = try await creator.enrollment()
        XCTAssertTrue(creator.lab.world.act(on: creator.main) { peer, _ in
            peer.heldRequests.first { $0.itemID == first.request.requestID }?.device == first.association.mainPhone
        })
        try creator.receipt(first)
        try await creator.pump("creator's own enrollment receipt") {
            creator.lab.report?.enrollmentResult == first.result
        }
        let (request, device) = try await second.secondRequest(alongside: first)
        if misdeliver { try await second.rejectForeignReply(first, device: device) }

        // Work has one open offer at a time. Redeem A's before issuing B's.
        _ = try await creator.joinPhone(first)
        let reply = try await second.secondReply(request, device: device, after: first, creator: creator)
        try second.receipt(reply)
        try await second.pump("second phone's matching numbered receipt alone") {
            second.lab.report?.enrollmentResult == reply.result &&
                second.lab.endpoints[.legacy]?.front.snapshot.storedThrough == (misdeliver ? 2 : 1)
        }
        XCTAssertTrue(second.lab.reservations.isEmpty && second.store.captureChat(second.lab.extraKey.hex) == nil)
        let target = try await second.joinPhone(reply)
        try await second.exchangeFromSecondPhone(target, with: creator, first: first.association, second: reply.association)
    }

    @MainActor
    func testSecondPhoneCatchesUpAfterLostCreateReplyWithoutChangingChat() async throws {
        try await secondPhoneExchange(dropReply: true, misdeliver: false)
    }

    @MainActor
    func testSecondPhoneRejectsCreatorGrantAndLateReceiptThenUsesOwnEnrollment() async throws {
        try await secondPhoneExchange(dropReply: false, misdeliver: true)
    }
}

private extension PeerRouterLab {
    // Start in app order, before the first host report or scanner approval.
    func launchApp(_ owner: RouterInstallation,
                   check: @escaping @MainActor (LinkPublicKey) throws -> Void) async throws -> AppStore {
        let json = directory.json
        world.act { _, main, _ in
            main.stateSections["assistants"] = .object([.init("computer", json)])
            main.echo = true
        }
        world.act(on: peer) { other, _ in other.echo = true }
        let gate = ScannerConsent()
        router = owner.synchronous(consent: { [unowned self] offer in
            approvals.append(offer.assistant)
            return approvals == [directory.computer] && gate.consume(offer)
        }, scanner: gate) { scanner in
            Router.Factory(slots: { [unowned self] in slots },
                open: { [unowned self] slot in
                    let endpoint = try open(slot)
                    guard slot == .legacy else { return endpoint }
                    let main = try XCTUnwrap(endpoints[slot])
                    main.scannerConsent = scanner
                    return Router.Endpoint(link: CreationChat(main))
                },
                association: { [unowned self] key in
                    XCTAssertEqual(key, directory.computer, "Inherited enrollment used scanner authority")
                    return .legacy
                },
                reserve: { [unowned self] in try reserve($0) },
                enrollmentAssociation: { [unowned self] key in
                    try check(key)
                    guard key == extraKey, endpoints[.additional(key)]?.keys.current == nil else {
                        throw LinkSlotFactory.Failure.inconsistentSlot
                    }
                    return slots.contains(.additional(key)) ? .additional(key) : nil
                })
        }
        let defaults = try XCTUnwrap(ScanDefaults(suiteName: UUID().uuidString))
        let store = AppStore(link: router, isLive: true, updateDefaults: defaults, scannerConsent: gate)
        XCTAssertTrue(owner.installed === router)
        owner.startAppEnrollment(router, using: installedWake)
        XCTAssertNil(scheduledDelay)
        try await wait("vacant app installation") { router.stateKnown && endpoints[.legacy]?.enrollmentVacant == true }
        XCTAssertNil(scheduledDelay)
        let scanner = PairingScanner(now: { [world] in world.clock.current.seconds })
        scanner.open(store)
        scanner.read(try world.offer(), input: scanner.input, camera: true)
        let review = try XCTUnwrap(scanner.review)
        XCTAssertEqual(review.assistant, mainID)
        XCTAssertTrue(approvals.isEmpty && operations.isEmpty)
        scanner.connect(review.id)
        try await wait("app discovery after one approved scan") {
            scanner.ready != nil && report?.directory == directory && report?.refreshing == false &&
                store.current?.state == .idle && router.pairing == nil && scheduledDelay == 0
        }
        let primary = try XCTUnwrap(scanner.ready)
        XCTAssertTrue(scanner.finish(primary))
        XCTAssertEqual(store.target, primary)
        XCTAssertNil(gate.active)
        assertPrimaryOnly()
        let reload = try XCTUnwrap(router.onChange)
        router.onChange = { [weak self] in
            reload()
            self?.checkPublication()
        }
        return store
    }

    func waitForAppEnrollmentEnd(_ result: AssistantOperationResult) async throws {
        try await wait("app enrollment to end after the receipt") {
            turn == nil && report?.enrollmentResult == result && report?.enrolling == nil
        }
    }

    func rejectAsRevoked(_ reply: Reply) async throws {
        let operation = try AssistantOperation(request: reply.request, assistant: directory.computer,
                                               pairing: reply.association.mainPairing)
        let revoked = try AssistantOperationResult(for: operation, code: .revoked)
        expected = revoked
        try world.act { _, main, now in
            try main.finishHeldOperation(reply.request, result: revoked, now: now)
            main.answerRequests = true
        }
        try await waitForAppEnrollmentEnd(revoked)
        try grant(reply, barrier: "after-revocation")
        try await wait("message following the invalidated grant") {
            router.messages(for: mainID).map(\.text) == ["after-revocation"]
        }
        XCTAssertNil(scheduledDelay)
        XCTAssertEqual(operations.count, 1)
        assertPrimaryOnly()
    }
}

extension PeerRouterTests {
    @MainActor
    func testAppEnrollmentFirstStartJoinsBothChatsWithoutChangingSelection() async throws {
        let lab = try PeerRouterLab()
        addTeardownBlock { try await lab.stop() }
        let owner = RouterInstallation(now: { [clock = lab.world.clock] in clock.current.seconds })
        let store = try await lab.launchApp(owner) { _ in }
        let primary = try XCTUnwrap(store.target)
        owner.startAutomaticEnrollment(lab.router) { _, _ in XCTFail("Replaced app start"); return {} }
        let reply = try await lab.begin()
        try await lab.receiptAlone(reply)
        XCTAssertNil(store.captureChat(lab.extraKey.hex))
        try await lab.join(reply)
        XCTAssertEqual(store.target, primary)
        XCTAssertEqual(store.captureChat(lab.extraKey.hex)?.pairing, reply.association.device.hex)
        try await lab.exchangeMarkers(reply)
    }

    @MainActor
    func testAppEnrollmentUnreadableAssociationCannotUseScannerFallback() async throws {
        let lab = try PeerRouterLab()
        addTeardownBlock { try await lab.stop() }
        let owner = RouterInstallation(now: { [clock = lab.world.clock] in clock.current.seconds })
        var checked: [LinkPublicKey] = []
        let store = try await lab.launchApp(owner) { key in
            checked.append(key)
            throw LinkSlotFactory.Failure.unavailable
        }
        let reply = try await lab.begin()
        try await lab.receiptAlone(reply)
        XCTAssertTrue(checked.isEmpty)
        try lab.grant(reply)
        try await lab.waitForAppEnrollmentEnd(reply.result)
        XCTAssertEqual(checked, [lab.extraKey])
        XCTAssertEqual(store.target, store.captureChat(lab.mainID))
        XCTAssertNil(store.captureChat(lab.extraKey.hex))
        lab.assertPrimaryOnly()
    }

    @MainActor
    func testAppEnrollmentExistingMainRejectsGrantAfterRevocation() async throws {
        let (lab, owner) = try await installed()
        owner.startAppEnrollment(lab.router, using: lab.installedWake)
        let reply = try await lab.begin()
        try await lab.rejectAsRevoked(reply)
    }

    @MainActor
    func testAppEnrollmentLegacyReplyInvalidatesQueuedStart() async throws {
        let (lab, owner) = try await installed()
        owner.startAppEnrollment(lab.router, using: lab.installedWake)
        XCTAssertEqual(lab.scheduledDelay, 0)
        try await lab.refreshWithoutDirectory()
        try await lab.assertPrimaryChat()
    }

    @MainActor
    func testAppEnrollmentExistingMainWaitsForFreshDirectoryAfterStaleReply() async throws {
        let (lab, owner) = try await installed()
        let main = try XCTUnwrap(lab.router.capture(lab.mainID))
        let current = lab.directory
        let stale = try ComputerDirectory(computer: current.computer, revision: current.revision - 1,
                                          name: current.name, reason: current.reason, entries: current.entries)
        @MainActor func refresh(_ directory: ComputerDirectory) async throws {
            let access = try XCTUnwrap(lab.report?.access)
            lab.world.clock.advance(seconds: 2)
            try lab.world.act { _, peer, now in
                peer.stateSections["assistants"] = .object([.init("computer", directory.json)])
                try peer.stateChanged(now: now)
            }
            try await lab.wait("completed directory inquiry") {
                lab.report?.access != nil && lab.report?.access != access && lab.report?.refreshing == false
            }
        }
        try await refresh(stale)
        owner.startAppEnrollment(lab.router, using: lab.installedWake)
        XCTAssertNil(lab.report?.directory)
        // It gave its list before enrollment started: only that is asked.
        XCTAssertEqual(lab.scheduledDelay, 2)
        XCTAssertTrue(lab.operations.isEmpty)
        lab.assertPrimaryOnly()
        try await refresh(current)
        try await lab.wait("fresh eligible main to schedule enrollment") {
            lab.report?.directory == current && lab.scheduledDelay == 0
        }
        let reply = try await lab.begin()
        try await lab.receiptAlone(reply)
        try await lab.join(reply)
        XCTAssertEqual(lab.router.capture(lab.mainID), main)
    }

    @MainActor
    func testAppEnrollmentMissingAuthorityOnlyRefreshes() async throws {
        let (lab, owner) = try await installed(supportsEnrollment: false)
        owner.startAppEnrollment(lab.router, using: lab.installedWake)
        XCTAssertEqual(lab.scheduledDelay, 2)
        try await lab.legacyRefresh()
    }

    @MainActor
    func testAppEnrollmentCannotReplaceEarlierOptOut() async throws {
        let (lab, owner) = try await installed()
        owner.startAutomaticEnrollment(lab.router, firstKeys: false, using: lab.installedWake)
        owner.startAppEnrollment(lab.router) { _, _ in XCTFail("Replaced opt-out"); return {} }
        try await lab.legacyRefresh()
    }

    @MainActor
    func testAppEnrollmentRefusedAndForeignOwnersCannotStart() async throws {
        let (lab, owner) = try await installed()
        let foreign = RouterInstallation()
        let unexpected: AutomaticEnrollment.Wake = { _, _ in XCTFail("Unowned enrollment"); return {} }
        let unavailable = AssistantLinkRouter.Factory(
            slots: { throw TestFailure.injected }, open: { _ in throw TestFailure.injected },
            association: { _ in throw TestFailure.injected }, reserve: { _ in throw TestFailure.injected })
        var reentered: AssistantLinkRouter?
        let other = foreign.synchronous(consent: { _ in false }, scanner: nil) { _ in
            reentered = foreign.synchronous(consent: { _ in false }, scanner: nil) { _ in
                XCTFail("Unexpected second installation")
                return unavailable
            }
            return unavailable
        }
        let refused = try XCTUnwrap(reentered)
        XCTAssertTrue(refused.installationRefused)
        XCTAssertTrue(foreign.installed === other)
        XCTAssertTrue(other.needsCatalogRecovery)
        foreign.startAppEnrollment(refused, using: unexpected)
        foreign.startAppEnrollment(lab.router, using: unexpected)
        owner.startAppEnrollment(refused, using: unexpected)
        owner.startAppEnrollment(other, using: unexpected)
        XCTAssertNil(lab.scheduledDelay)
        XCTAssertTrue(lab.operations.isEmpty)
        owner.startAutomaticEnrollment(lab.router, using: lab.installedWake)
        try await lab.legacyRefresh()
    }
}

// PeerRouterEndpoint reserves its one scan for slot zero. A computer
// scanned after an independent pairing gets a new, key-specific slot.
private final class ExtraOnlyScan: AssistantEnrollmentEndpoint, EnrollmentPeer {
    let base: PeerRouterEndpoint
    let gate: ScannerConsent
    private(set) var scans = 0

    init(_ base: PeerRouterEndpoint, gate: ScannerConsent) {
        self.base = base
        self.gate = gate
    }

    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) {
        scans += 1
        let ticket = PairingTicket()
        guard scans == 1, slot.assistant != nil,
              gate.bind(code, ticket: ticket, cancel: { [weak base] in base?.front.cancel(ticket) }) else {
            XCTFail("Unexpected scan or missing approval")
            return completion(.withdrawn)
        }
        base.front.pair(code: code, ticket: ticket) { refusal in
            XCTAssertNil(refusal)
            completion(refusal == nil ? nil : .storage)
        }
    }

    var slot: LinkSlot { base.slot }
    var onChange: (() -> Void)? {
        get { base.onChange }
        set { base.onChange = newValue }
    }
    @MainActor var enrollmentFront: ChatFront? { base.enrollmentFront }
    @MainActor var enrollmentLive: Bool { base.enrollmentLive }
    @MainActor var enrollmentVacant: Bool { base.enrollmentVacant }
    @MainActor var pendingEnrollmentDevice: String? { base.pendingEnrollmentDevice }
    @MainActor func withdrawEnrollment(device: String) { base.withdrawEnrollment(device: device) }
    @MainActor func transfer(_ target: AssistantIdentity, using access: AssistantDesk.Access,
                             to destination: EnrollmentPeer, intent: EnrollmentIntent) async -> Bool {
        XCTFail("Unexpected enrollment from a scanned computer")
        return false
    }
    @MainActor func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access) async -> Bool {
        await base.assistantIntent(intent, using: access)
    }
    func assistantOperations(for id: String) -> AssistantDesk.Report? { base.assistantOperations(for: id) }
    var stateKnown: Bool { base.stateKnown }
    var assistants: [Assistant] { base.assistants }
    var pairing: PairingWait? { base.pairing }
    var pairingRemoved: String? { base.pairingRemoved }
    func pairingID(for id: String) -> String? { base.pairingID(for: id) }
    func chatID(for id: String) -> String? { base.chatID(for: id) }
    func composerGeneration(for id: String) -> Int { base.composerGeneration(for: id) }
    func messages(for id: String) -> [ChatMessage] { base.messages(for: id) }
    func send(_ draft: Draft, to id: String) { base.send(draft, to: id) }
    func remote(for id: String) -> RemoteView? { base.remote(for: id) }
    func markRead(assistantID id: String) {
        XCTAssertEqual(id, slot.assistant?.hex)
        base.front.view(assistant: nil)
    }
    var notice: String? { nil }
    func dismissNotice() { XCTFail() }
    func cancelPairing() { XCTFail() }
    func dismissPairingRemoved() { XCTFail() }
    func forget(assistantID: String, pairing: String?) { XCTFail() }
    func deleteChat(assistantID: String) { XCTFail() }
    func composer(for id: String) -> ComposerState { ComposerState() }
    func compose(_ text: String, for id: String) { XCTFail() }
    func record(_ on: Bool, for id: String) { XCTFail() }
    func setFullQuality(_ on: Bool, for id: String) { XCTFail() }
    func attach(_ file: PickedFile, for id: String) { XCTFail() }
    func detach(_ fileID: UUID, for id: String) { XCTFail() }
    func sendComposed(to id: String, compressTooLarge: Bool) { XCTFail() }
    func sendRecording(_ audio: PickedFile?, to id: String, compressTooLarge: Bool, voiceOnly: Bool) { XCTFail() }
    func choose(_ choice: Choice, in messageID: UUID, assistantID: String) { XCTFail() }
    func retry(_ messageID: UUID, assistantID: String) { XCTFail() }
    func stop(assistantID: String) { XCTFail() }
    func perform(_ action: AssistantAction, assistantID: String) { XCTFail() }
    func update(_ settings: AssistantSettings, assistantID: String) { XCTFail() }
    func status(for id: String) -> StatusSnapshot { StatusSnapshot() }
    func settings(for id: String) -> AssistantSettings { AssistantSettings() }
    func providers(for id: String) -> [ProviderOption] { [] }
    func models(for id: String, providerID: String) -> [ModelOption] { [] }
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { [] }
    func relays(for id: String) -> [Relay] { [] }
    func addProvider(_ request: ProviderRequest, assistantID: String, completion: @escaping (ProviderCheck) -> Void) { XCTFail() }
    func removeProvider(_ providerID: String, assistantID: String) { XCTFail() }
    func chatGPTSignInURL(assistantID: String) -> URL { XCTFail(); return URL(string: "about:blank")! }
    func finishChatGPTSignIn(assistantID: String, completion: @escaping (ProviderCheck) -> Void) { XCTFail() }
    func rename(assistantID: String, to name: String) { XCTFail() }
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? { XCTFail(); return nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { XCTFail(); return nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
    func refreshRemote(assistantID: String) { XCTFail() }
    func hostPicker(open: Bool, assistantID: String) { XCTFail() }
    func hostRetry(assistantID: String) { XCTFail() }
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
}

private extension PeerRouterLab {
    var extraReport: AssistantDesk.Report? { router.assistantOperations(for: extraKey.hex) }

    func launchExtraOnly(_ owner: RouterInstallation, slot: LinkSlot) async throws -> (AppStore, PeerRouterEndpoint) {
        if slot != .legacy { slots.append(slot) }
        let extra = try PeerRouterEndpoint(slot: slot, world: world, hop: hop)
        endpoints[slot] = extra
        try await wait("vacant independent host") { extra.enrollmentVacant }
        let offer = try world.act(on: peer) { work, now in
            work.echo = true
            return try work.offer(now: now)
        }
        _ = try await extra.front.host.pair(payload: offer)
        try await wait("independent pairing") {
            extra.enrollmentLive && extra.front.remote?.operations.refreshing == false
        }
        let scope = try XCTUnwrap(extra.front.scope)
        try world.act(on: peer) { try $0.post("Earlier chat", now: $1) }
        try await wait("acknowledged history before app startup") {
            extra.front.rows.map(\.text) == ["Earlier chat"] &&
                world.act(on: peer) { work, _ in work.devices.first?.acknowledged == 1 }
        }
        let history = extra.front.rows
        world.setOffline(true)
        world.dropConnections()
        try await wait("old reading retired") {
            extra.front.snapshot.relaysUp == 0 && extra.front.remote?.operations.access == nil
        }

        let gate = ScannerConsent()
        router = owner.synchronous(consent: { [unowned self] offer in
            guard gate.consume(offer) else { return false }
            approvals.append(offer.assistant)
            return true
        }, scanner: gate) { scanner in
            Router.Factory(slots: { [unowned self] in slots },
                open: { [unowned self] requested in
                    let endpoint: PeerRouterEndpoint
                    let link: AssistantLink
                    if requested == slot {
                        opened.append(requested)
                        endpoint = extra
                        link = CreationChat(extra)
                    } else {
                        _ = try open(requested)
                        endpoint = try XCTUnwrap(endpoints[requested])
                        link = ExtraOnlyScan(endpoint, gate: scanner)
                    }
                    return Router.Endpoint(link: link,
                        foreground: { endpoint.front.onHost { await $0.foreground() } },
                        background: { endpoint.front.onHost { await $0.background() } })
                },
                association: { [unowned self] key in
                    XCTAssertEqual(approvals, reservations + [key])
                    guard key != extraKey, !slots.contains(.additional(key)) else {
                        throw LinkSlotFactory.Failure.inconsistentSlot
                    }
                    return nil
                },
                reserve: { [unowned self] key in
                    reservations.append(key)
                    XCTAssertEqual(reservations, approvals)
                    let reserved = LinkSlot.additional(key)
                    slots.append(reserved)
                    return reserved
                },
                enrollmentAssociation: { _ in
                    XCTFail("Automatic enrollment consulted a destination")
                    throw TestFailure.injected
                })
        }
        let defaults = try XCTUnwrap(ScanDefaults(suiteName: UUID().uuidString))
        let store = AppStore(link: router, isLive: true, updateDefaults: defaults, scannerConsent: gate)
        owner.startAppEnrollment(router, using: installedWake)
        XCTAssertTrue(owner.installed === router)
        XCTAssertNil(extraReport?.access)
        world.clock.advance(seconds: 6)
        world.setOffline(false)
        // Reboot the host from its existing link document and device.
        await extra.front.host.start()
        try await wait("installed app to rediscover only the original chat") {
            router.enrollmentReady && extra.enrollmentLive && extraReport?.access != nil &&
                extraReport?.refreshing == false && store.current?.state == .idle
        }
        XCTAssertEqual(extra.front.scope, scope)
        XCTAssertTrue(extra.front.rows == history)
        XCTAssertEqual(store.target?.pairing, scope.device)
        XCTAssertEqual(store.target?.chat, ChatFront.identity(scope))
        XCTAssertEqual(store.messages.map(\.text), ["Earlier chat"])
        return (store, extra)
    }

    func assertExtraOnly(_ store: AppStore, _ extra: PeerRouterEndpoint, _ original: AssistantTarget) throws {
        XCTAssertEqual(store.target, original)
        XCTAssertEqual(store.assistants.map(\.id), [extraKey.hex])
        XCTAssertEqual(store.current?.name, "Work")
        XCTAssertTrue(store.pairedComputers.isEmpty)
        XCTAssertNil(AssistantSettingsScope(from: ChatOrigin(store), in: store))
        XCTAssertTrue(store.canOpenScanner)
        XCTAssertNil(router.capture(mainID))
        XCTAssertNil(router.pairing)
        let route = try XCTUnwrap(router.capture(extraKey.hex))
        // The adapter and factory support enrollment. Only the authenticated
        // reading can decide whether this connection is a main.
        XCTAssertTrue(router.canIssueFirstKey(from: route))
        let report = try XCTUnwrap(extraReport)
        XCTAssertNotNil(report.access)
        XCTAssertNil(report.directory)
        XCTAssertNil(report.enrolling)
        XCTAssertNil(report.enrollmentResult)
        XCTAssertNil(report.pending)
        XCTAssertNil(report.receipt)
        XCTAssertEqual(sequence, 0)
        XCTAssertTrue(approvals.isEmpty && reservations.isEmpty)
        XCTAssertEqual(opened, extra.slot == .legacy ? [.legacy] : [.legacy, .additional(extraKey)])
        XCTAssertEqual(slots, opened)
        XCTAssertEqual(extra.keys.saves, 1)
        XCTAssertEqual(extra.scans, 0)
        XCTAssertTrue(world.act { _, main, _ in main.devices.isEmpty && main.paired.isEmpty && main.requests.isEmpty })
        XCTAssertTrue(world.act(on: peer) { work, _ in
            work.paired.count == 1 && work.devices.count == 1 && work.devices.first?.key.hex == original.pairing &&
                work.devices.first?.association == nil &&
                work.requests.allSatisfy { $0.type == .stateGet && !$0.has("operation") }
        })
    }

    func stopExtraOnly(other: PeerAssistant) async throws {
        let work = peer
        let endpoint = endpoints[.additional(extraKey)] ?? endpoints[.legacy]
        let owner = endpoint?.front.remote?.operations.access?.owner
        let history = endpoint?.front.rows
        defer {
            world.act { _, main, _ in main.stop(); work.stop(); other.stop() }
            world.settle()
            XCTAssertEqual(world.connections, 0)
        }
        router?.onChange = nil
        router?.background()
        turn?.cancel()
        for endpoint in endpoints.values { endpoint.front.onHost { await $0.stop() } }
        try await wait("independent hosts stopped") {
            turn == nil && endpoints.values.allSatisfy { $0.front.ended }
        }
        guard let endpoint, let owner else { return XCTFail("Missing independent pairing at shutdown") }
        var expected = AssistantJournal(owner: owner)
        if endpoint.slot != .legacy { try expected.bind(directory.computer, resolved.entries[1].identity) }
        XCTAssertEqual(try endpoint.chat.assistantJournal(owner), expected)
        guard case .value(let rows) = endpoint.chat.rows(of: extraKey.hex) else { throw TestFailure.injected }
        XCTAssertTrue(rows == history)
    }
}

extension PeerRouterTests {
    @MainActor
    func testExtraOnlyAppPickerBindingCannotEnrollOrManageAfterReconnect() async throws {
        let lab = try PeerRouterLab()
        let world = lab.world
        let sibling = world.addAssistant(name: "Study")
        addTeardownBlock { try await lab.stopExtraOnly(other: sibling) }
        let owner = RouterInstallation(now: { world.clock.current.seconds })
        let (store, extra) = try await lab.launchExtraOnly(owner, slot: .additional(lab.extraKey))
        let original = try XCTUnwrap(store.target)
        let first = try XCTUnwrap(lab.extraReport?.access)
        XCTAssertNil(lab.extraReport?.picker)
        try lab.assertExtraOnly(store, extra, original)

        // The extra can identify itself in its picker. Even a complete
        // directory for its real computer arrived on the wrong connection.
        let key = world.act(on: sibling) { peer, _ in peer.publicKey }
        let study = try AssistantIdentity(id: "study", generation: "third", key: key)
        let roster = try ComputerDirectory(computer: lab.resolved.computer, revision: 4, name: "Desktop", reason: nil,
            entries: lab.resolved.entries + [.init(identity: study, character: .hugo, name: "Study", state: .free)])
        let basis = try PickerBasis(computer: roster.computer, target: roster.entries[1].identity,
                                    basis: String(repeating: "b", count: 64))
        let model = try PickerModel(id: "small", label: "Small", efforts: [.high], defaultEffort: .high)
        let provider = try PickerProvider(id: "chatgpt", label: "ChatGPT", model: model.id, effort: .high, models: [model])
        let picker = try PickerSnapshot(context: basis, providers: [provider], active: provider.id)
        world.act(on: lab.peer) { work, _ in
            work.stateSections["assistants"] = .object([.init("computer", roster.json)])
            work.stateSections["providers"] = .object([.init("picker", picker.json)])
        }
        let before = world.act(on: lab.peer) { work, _ in work.requests.count }
        world.clock.advance(seconds: 2)
        let refreshed = await lab.router.assistantIntent(.refresh, using: first)
        XCTAssertTrue(refreshed)
        try await lab.wait("authenticated extra picker and completed directory inquiry") {
            lab.extraReport?.picker == picker && lab.extraReport?.refreshing == false
        }
        let reads = world.act(on: lab.peer) { work, _ in work.requests.dropFirst(before) }
        XCTAssertEqual(reads.filter(AssistantDiscovery.wantsDirectory).count, 1)
        XCTAssertEqual(reads.filter(AssistantDiscovery.wantsPicker).count, 1)
        let bound = try XCTUnwrap(lab.extraReport?.access)
        XCTAssertNotEqual(bound, first)
        try lab.assertExtraOnly(store, extra, original)

        let create = try AssistantOperation(operationID: "another", computer: roster.computer,
            target: roster.entries[0].identity, revision: roster.revision,
            action: .create(name: "Other", character: .tofu, choice: nil))
        XCTAssertTrue(create.matches(roster))
        for _ in 0..<2 {
            let previous = try XCTUnwrap(lab.extraReport?.access)
            lab.router.background()
            world.setOffline(true)
            world.dropConnections()
            try await lab.wait("extra disconnected") {
                extra.front.snapshot.relaysUp == 0 && lab.extraReport?.access == nil
            }
            XCTAssertEqual(store.target, original)
            world.clock.advance(seconds: 6)
            world.setOffline(false)
            owner.startAppEnrollment(lab.router, using: lab.installedWake)
            lab.router.foreground()
            try await lab.wait("fresh extra reading after wake") {
                extra.enrollmentLive && lab.extraReport?.access != previous &&
                    lab.extraReport?.picker == picker && lab.extraReport?.refreshing == false
            }
            let current = try XCTUnwrap(lab.extraReport?.access)
            XCTAssertEqual(current.owner, first.owner)
            for access in [previous, current] {
                let submitted = await lab.router.assistantIntent(.submit(create), using: access)
                XCTAssertFalse(submitted)
                let enrolled = await lab.router.enrollAssistant(study, using: access)
                XCTAssertFalse(enrolled)
            }
            try lab.assertExtraOnly(store, extra, original)
        }
        world.act { _, main, _ in main.stop() }
        XCTAssertTrue(store.send(Draft(text: "independent"), to: original))
        try await lab.wait("independent reply while main is stopped") {
            extra.front.rows.last?.text == "Echo: independent" && extra.front.rows.dropFirst().first?.state == .accepted &&
                world.act(on: lab.peer) { work, _ in work.devices.first?.acknowledged == 2 }
        }
        XCTAssertEqual(store.messages.map(\.text), ["Earlier chat", "independent", "Echo: independent"])
        XCTAssertTrue(store.messages.allSatisfy { $0.chatTarget == original })
        XCTAssertEqual(world.act(on: lab.peer) { work, _ in work.texts }, ["independent"])
        XCTAssertNil(store.captureChat(key.hex))
        XCTAssertTrue(world.act(on: sibling) { peer, _ in
            peer.devices.isEmpty && peer.paired.isEmpty && peer.requests.isEmpty && peer.texts.isEmpty
        })
        try lab.assertExtraOnly(store, extra, original)
    }
}

private extension PeerRouterLab {
    func scanMain(_ code: String, directory: ComputerDirectory, store: AppStore) async throws -> AssistantTarget {
        let scanner = PairingScanner(now: { [world] in world.clock.current.seconds })
        scanner.open(store)
        defer { scanner.close() }
        let origin = try XCTUnwrap(store.target)
        let prior = approvals
        scanner.read(code, input: scanner.input, camera: true)
        let review = try XCTUnwrap(scanner.review)
        XCTAssertEqual(review.assistant, directory.computer.hex)
        // The exact code under review still has no authorization.
        var refusal: PairingProblem?
        router.pair(code: code) { refusal = $0 }
        XCTAssertEqual(refusal, .withdrawn)
        XCTAssertEqual(approvals, prior)
        XCTAssertEqual(reservations, prior)
        XCTAssertNil(router.capture(review.assistant))
        scanner.connect(review.id)
        try await wait("explicitly approved computer and its own directory") {
            scanner.problem != nil || (scanner.ready != nil && router.pairing == nil &&
                router.assistants.contains { $0.id == review.assistant && $0.state == .idle } &&
                router.assistantOperations(for: review.assistant)?.directory == directory &&
                router.assistantOperations(for: review.assistant)?.refreshing == false)
        }
        XCTAssertNil(scanner.problem)
        XCTAssertEqual(store.target, origin)
        let main = try XCTUnwrap(scanner.ready)
        XCTAssertTrue(scanner.finish(main))
        XCTAssertEqual(store.target, main)
        XCTAssertEqual(approvals, prior + [directory.computer])
        XCTAssertEqual(reservations, approvals)
        XCTAssertEqual(opened, [.legacy] + approvals.map { .additional($0) })
        let route = try XCTUnwrap(router.capture(review.assistant))
        let link = try XCTUnwrap(router.activeLink(for: route) as? ExtraOnlyScan)
        XCTAssertEqual(link.scans, 1)
        XCTAssertEqual(link.base.keys.saves, 1)
        return main
    }

    func rejectStaleMain(_ other: PeerAssistant, directory: ComputerDirectory) async throws {
        let id = directory.computer.hex
        let access = try XCTUnwrap(router.assistantOperations(for: id)?.access)
        let queued = try XCTUnwrap(alarm)
        XCTAssertEqual(queued.delay, 0)
        world.clock.advance(seconds: 2)
        try world.act(on: other) { peer, now in
            peer.stateSections["assistants"] = .object([.init("computer", directory.json)])
            try peer.stateChanged(now: now)
        }
        try await wait("stale main reading retired the eligible row") {
            guard let report = router.assistantOperations(for: id) else { return false }
            return report.access != nil && report.access != access && !report.refreshing
        }
        XCTAssertNil(router.assistantOperations(for: id)?.directory)
        // Only the question for a newer list is left.
        XCTAssertEqual(scheduledDelay, 2)
        turn = Task { @MainActor [weak self] in
            await queued.fire()
            await queued.fire()
            self?.turn = nil
        }
        try await wait("cancelled enrollment wake to return twice") { turn == nil }
        let edit = try AssistantOperation(operationID: "rename", computer: directory.computer,
            target: directory.entries[1].identity, revision: directory.revision, action: .edit(name: "New", character: nil))
        XCTAssertTrue(edit.matches(directory))
        let current = try XCTUnwrap(router.assistantOperations(for: id)?.access)
        for reading in [access, current] {
            let changed = await router.assistantIntent(.submit(edit), using: reading)
            XCTAssertFalse(changed)
            let enrolled = await router.enrollAssistant(directory.entries[1].identity, using: reading)
            XCTAssertFalse(enrolled)
        }
        XCTAssertEqual(scheduledDelay, 2)
        XCTAssertTrue(world.act(on: other) { peer, _ in peer.requests.allSatisfy { $0.type == .stateGet } })
    }

    func refreshNamesake(_ roster: ComputerDirectory) async throws {
        let id = roster.computer.hex
        let previous = try XCTUnwrap(router.assistantOperations(for: id)?.access)
        try fire(after: 30)
        try await wait("scheduled refresh on the computer with the offline extra") {
            guard let report = router.assistantOperations(for: id) else { return false }
            return turn == nil && report.access != nil && report.access != previous &&
                report.directory == roster && !report.refreshing
        }
    }
}

extension PeerRouterTests {
    @MainActor
    func testExtraOnlyAppLegacyChatJoinsOnlyMatchingComputerAfterConsent() async throws {
        let lab = try PeerRouterLab()
        let world = lab.world
        let other = world.addAssistant(name: "Bree")
        addTeardownBlock { try await lab.stopExtraOnly(other: other) }
        let owner = RouterInstallation(now: { world.clock.current.seconds })
        let (store, extra) = try await lab.launchExtraOnly(owner, slot: .legacy)
        let old = try XCTUnwrap(store.target)
        let oldRoute = try XCTUnwrap(lab.router.capture(lab.extraKey.hex))
        let saved = try XCTUnwrap(store.messages.first?.id)
        XCTAssertNil(lab.extraReport?.picker)
        store.send(Draft(text: "before approval"))
        try await lab.wait("unassociated legacy chat reply") {
            store.messages.map(\.text) == ["Earlier chat", "before approval", "Echo: before approval"] &&
                extra.front.rows.dropFirst().first?.state == .accepted
        }
        let history = store.messages.map(\.id)
        try lab.assertExtraOnly(store, extra, old)

        let key = world.act(on: other) { peer, _ in peer.publicKey }
        let main = try AssistantIdentity(id: "default", generation: "primary", key: key)
        func namesake(_ revision: Int64, work: AssistantIdentity, state: ComputerDirectory.State) throws -> ComputerDirectory {
            try ComputerDirectory(computer: key, revision: revision, name: "Desktop", reason: nil, entries: [
                .init(identity: main, character: .bree, name: "Bree", state: .free),
                .init(identity: work, character: .ginger, name: "Work", state: state)
            ])
        }
        let unresolved = try namesake(5, work: lab.target, state: .free)
        let code = try world.act(on: other) { peer, now in
            peer.stateSections["assistants"] = .object([.init("computer", unresolved.json)])
            return try peer.offer(now: now)
        }
        let foreign = try await lab.scanMain(code, directory: unresolved, store: store)
        XCTAssertTrue(store.selectChat(old))
        let foreignGroup = try XCTUnwrap(store.pairedComputers.first)
        XCTAssertEqual(foreignGroup.main, foreign)
        XCTAssertEqual(foreignGroup.members.map(\.target), [foreign, nil])
        XCTAssertNil(AssistantSettingsScope(from: ChatOrigin(store), in: store))
        XCTAssertNil(world.device)
        // An older reply even claims this exact key. It cannot consume
        // the queued first-key wake or adopt the unassociated chat.
        let stale = try namesake(4, work: lab.resolved.entries[1].identity, state: .free)
        try await lab.rejectStaleMain(other, directory: stale)
        // The names of the last valid list stay. The older one adds nothing.
        XCTAssertEqual(store.pairedComputers.map(\.revision), [String(unresolved.revision)])
        XCTAssertEqual(store.pairedComputers.first?.members.map(\.target), [foreign, nil])
        XCTAssertEqual(store.pairedComputers.first?.canCreate, false)
        XCTAssertEqual(store.target, old)
        XCTAssertNil(lab.router.capture(lab.mainID))
        XCTAssertEqual(lab.reservations, [key])

        let otherWork = world.addAssistant(name: "Work")
        let otherKey = world.act(on: otherWork) { work, _ in work.stop(); return work.publicKey }
        let distinct = try AssistantIdentity(id: "work", generation: "second", key: otherKey)
        let offline = try namesake(6, work: distinct, state: .off)
        world.clock.advance(seconds: 2)
        try world.act(on: other) { peer, now in
            peer.stateSections["assistants"] = .object([.init("computer", offline.json)])
            try peer.stateChanged(now: now)
        }
        try await lab.wait("namesake remains unpaired on the fresh roster") {
            lab.router.assistantOperations(for: key.hex)?.directory == offline && lab.scheduledDelay == 30
        }
        owner.startAppEnrollment(lab.router, using: lab.installedWake)
        let resolved = lab.resolved
        world.act { _, peer, _ in peer.stateSections["assistants"] = .object([.init("computer", resolved.json)]) }
        let home = try await lab.scanMain(world.offer(), directory: resolved, store: store)
        XCTAssertTrue(store.selectChat(old))
        try await lab.refreshNamesake(offline)
        XCTAssertEqual(store.target, old)
        XCTAssertEqual(store.messages.map(\.id), history)
        XCTAssertNil(store.captureChat(otherKey.hex))
        let panel = AssistantPanel(assistants: store.assistants, selected: old, computers: store.pairedComputers)
        XCTAssertEqual(panel.sections.count, 2)
        let first = try XCTUnwrap(panel.sections.first { $0.id == .computer(foreign.assistant) })
        let second = try XCTUnwrap(panel.sections.first { $0.id == .computer(home.assistant) })
        XCTAssertNotEqual(first.name, second.name)
        XCTAssertEqual(first.rows.map(\.target), [foreign, nil])
        XCTAssertEqual(second.rows.map(\.target), [home, old])
        XCTAssertEqual(panel.current?.target, old)
        XCTAssertEqual(lab.router.capture(old.assistant), oldRoute)
        XCTAssertEqual(lab.reservations, [key, resolved.computer])
        XCTAssertEqual(extra.keys.saves, 1)
        XCTAssertTrue(store.send(Draft(text: "original chat"), to: old))
        try await lab.wait("reply in the same legacy history after both scans") {
            store.messages.count == 5 && store.messages.suffix(2).map(\.text) == ["original chat", "Echo: original chat"] &&
                extra.front.rows.dropFirst(3).first?.state == .accepted &&
                world.act(on: lab.peer) { work, _ in work.devices.first?.acknowledged == 3 }
        }
        XCTAssertEqual(store.messages.first?.id, saved)
        XCTAssertTrue(store.messages.allSatisfy { $0.chatTarget == old })
        XCTAssertTrue(world.texts.isEmpty && lab.operations.isEmpty)
        XCTAssertTrue(world.act(on: other) { peer, _ in peer.texts.isEmpty && peer.requests.allSatisfy { $0.type == .stateGet } })
        XCTAssertTrue(world.act(on: lab.peer) { work, _ in
            work.texts == ["before approval", "original chat"] && work.paired.count == 1 && work.devices.first?.association == nil &&
                work.requests.allSatisfy { $0.type == .stateGet }
        })
    }
}

private extension PeerAssistant {
    // Simulated computer answers only. The phone still has to discover the
    // picker and read activity through separate requests on this pairing.
    func setAIState(_ picker: PickerSnapshot, working: Bool, legacy: Bool = false) throws {
        let provider = try XCTUnwrap(picker.providers.first { $0.id == picker.active })
        let route = LinkJSON.object([.init("provider", .string(provider.id)), .init("model", .string(provider.model)),
                                     .init("effort", .string(provider.effort.rawValue))])
        stateSections["status"] = .object([.init("activity", .string(working ? "working" : "idle")), .init("route", route)]
            + (legacy ? [.init("version", .string("0.2.86"))] : []))
        stateSections["settings"] = .object([.init("route", route)])
        stateSections["providers"] = .object(legacy ? [] : [.init("picker", picker.json)])
        let models = provider.models.map {
            LinkJSON.object([.init("id", .string($0.id)), .init("label", .string($0.label))])
        }
        stateSections["models"] = .object([.init("provider", .string(provider.id)), .init("list", .array(models))])
        stateSections["hosts"] = nil
    }
}

private extension PeerRouterLab {
    // Both journals can now contain receipts. Inspect them only after the
    // hosts release their respective in-memory connections.
    func stopAI(main: PeerAssistant) async throws {
        let work = peer
        defer {
            world.act(on: main) { primary, _ in work.stop(); primary.stop() }
            world.settle()
            XCTAssertEqual(world.connections, 0)
        }
        let reports = endpoints.compactMapValues { $0.front.remote?.operations }
        router?.onChange = nil
        router?.background()
        turn?.cancel()
        for endpoint in endpoints.values { endpoint.front.onHost { await $0.stop() } }
        try await wait("AI hosts and enrollment stopped") {
            turn == nil && endpoints.values.allSatisfy { $0.front.ended }
        }
        XCTAssertEqual(reports.count, 2)
        for (slot, report) in reports {
            let endpoint = try XCTUnwrap(endpoints[slot])
            let owner = try XCTUnwrap(report.access?.owner)
            let journal = try endpoint.chat.assistantJournal(owner)
            XCTAssertEqual(journal.computer, resolved.computer)
            XCTAssertEqual(journal.identity, resolved.entries[slot == .legacy ? 0 : 1].identity)
            XCTAssertEqual(journal.receipt, report.receipt)
            XCTAssertNil(journal.pending)
            XCTAssertNil(journal.deferred)
            XCTAssertTrue(journal.attempts.isEmpty)
            for id in [mainID, extraKey.hex] {
                guard case .value(let rows) = endpoint.chat.rows(of: id) else { throw TestFailure.injected }
                XCTAssertTrue(rows.isEmpty, "Operation controls must never become chat messages")
            }
        }
    }
}

@MainActor
private final class JoinedAI {
    let phone: PeerRouterLab.Creation
    let work: AssistantTarget
    let main: AssistantTarget
    let original: PickerSnapshot
    let mainPicker: PickerSnapshot
    let mainReceipt: AssistantOperationResult
    let selection: PickerSelection
    var lab: PeerRouterLab { phone.lab }
    var store: AppStore { phone.store }
    var requests: [ControlMessage] { lab.world.act(on: lab.peer) { peer, _ in peer.requests } }

    init(_ phone: PeerRouterLab.Creation, work: AssistantTarget) throws {
        self.phone = phone
        self.work = work
        main = try XCTUnwrap(phone.primary)
        mainPicker = try XCTUnwrap(phone.lab.report?.picker)
        mainReceipt = try XCTUnwrap(phone.lab.report?.receipt)
        let roster = phone.lab.resolved
        let basis = try PickerBasis(computer: roster.computer, target: roster.entries[1].identity,
                                    basis: String(repeating: "b", count: 64))
        let first = try PickerModel(id: "org/first", label: "First", efforts: [.low], defaultEffort: .low, host: .automatic)
        let next = try PickerModel(id: "org/next", label: "Next", efforts: [.medium, .xhigh],
                                   defaultEffort: .medium, host: .automatic)
        let router = try PickerProvider(id: "openrouter", label: "OpenRouter", model: first.id,
                                        effort: .low, models: [first, next])
        original = try PickerSnapshot(context: basis, providers: mainPicker.providers + [router], active: mainPicker.active)
        selection = try PickerSelection(provider: "openrouter", model: "org/next", effort: .xhigh, host: .company("two"))
    }

    func activity(workBusy: Bool) async throws {
        let roster = lab.resolved
        let entries = try roster.entries.map { row in
            try ComputerDirectory.Entry(identity: row.identity, character: row.character, name: row.name,
                                        state: row.identity.isMain || workBusy ? .working : .free)
        }
        let directory = try ComputerDirectory(computer: roster.computer, revision: roster.revision,
                                              name: roster.name, reason: roster.reason, entries: entries)
        lab.world.clock.advance(seconds: 2)
        try lab.world.act(on: phone.main) { peer, now in
            try peer.setAIState(mainPicker, working: true)
            peer.stateSections["assistants"] = .object([.init("computer", directory.json)])
            try peer.stateChanged(now: now)
        }
        try await phone.pump("main activity and authenticated roster") {
            lab.report?.directory == directory && lab.report?.picker == mainPicker && lab.report?.refreshing == false &&
                lab.endpoints[.legacy]?.front.remote?.stateAskedAt == lab.world.clock.current.milliseconds &&
                store.assistants.first(where: { $0.chatTarget == main })?.state.isWorking == true
        }
    }

    func updateWork(_ picker: PickerSnapshot, busy: Bool, legacy: Bool = false) async throws {
        let previous = try XCTUnwrap(lab.extraReport?.access)
        let before = requests.filter(AssistantDiscovery.wantsPicker).count
        lab.world.clock.advance(seconds: 2)
        try lab.world.act(on: lab.peer) { peer, now in
            try peer.setAIState(picker, working: busy, legacy: legacy)
            try peer.stateChanged(now: now)
        }
        // The ordinary status and the picker can arrive in either order.
        // A previous reading may have exactly the same activity.
        let front = try XCTUnwrap(lab.endpoints[.additional(lab.extraKey)]?.front)
        // The app waits for no AI choices after an answer without them, so
        // the first ones can arrive after everything else. Not every
        // reading brings some that Work's chat takes.
        let brings = !legacy && picker.context.target == original.context.target
        try await phone.pump("new Work discovery and activity") {
            guard let report = lab.extraReport, report.access != previous, !report.refreshing,
                  !brings || report.picker == picker,
                  front.remote?.stateAskedAt == lab.world.clock.current.milliseconds,
                  let state = store.assistants.first(where: { $0.chatTarget == work })?.state else { return false }
            return busy ? state.isWorking : state == .idle
        }
        XCTAssertEqual(requests.filter(AssistantDiscovery.wantsPicker).count, before + 1)
        XCTAssertEqual(lab.extraReport?.access?.owner, previous.owner)
        XCTAssertNil(lab.extraReport?.directory)
    }

    func checkTraffic(_ expected: [AssistantOperation]) throws {
        func operations(_ peer: PeerAssistant, _ target: AssistantTarget) throws -> [AssistantOperation] {
            let (device, messages, key) = lab.world.act(on: peer) { peer, _ in
                (peer.devices.first, peer.requests, peer.publicKey)
            }
            let signer = try XCTUnwrap(device)
            XCTAssertEqual(signer.key.hex, target.pairing)
            XCTAssertEqual(store.aiReport(for: target)?.access?.owner.pairing, signer.pairingGeneration)
            XCTAssertEqual(key.hex, target.assistant)
            if target == work {
                let association = try XCTUnwrap(signer.association)
                XCTAssertEqual(association.device, signer.key)
                XCTAssertEqual(association.computer, lab.resolved.computer)
                XCTAssertEqual(association.target, original.context.target)
                XCTAssertEqual(association.mainPhone.hex, main.pairing)
                XCTAssertEqual(association.mainPairing, lab.report?.access?.owner.pairing)
            }
            // Count every write, including any unexpected legacy route_set.
            return try messages.filter { $0.type != .stateGet }.map {
                try AssistantOperation(request: $0, assistant: key, pairing: signer.pairingGeneration)
            }
        }
        let primary = try operations(phone.main, main)
        XCTAssertEqual(primary.map(\.action.kind), [.create, .enroll])
        XCTAssertEqual(try operations(lab.peer, work), expected)
        XCTAssertTrue(lab.world.act(on: phone.main) { peer, _ in peer.requests.allSatisfy { !$0.has("host_query") } })
        let queries = try requests.filter { $0.has("host_query") }.map { try PickerHostQuery(request: $0) }
        XCTAssertEqual(queries, [try PickerHostQuery(context: original.context, model: selection.model)])
        XCTAssertEqual(store.aiReport(for: main)?.picker, mainPicker)
        XCTAssertEqual(lab.report?.receipt, mainReceipt)
        XCTAssertNil(lab.report?.pending)
        XCTAssertNil(lab.report?.deferred)
        XCTAssertTrue(store.assistants.first { $0.chatTarget == main }?.state.isWorking == true)
    }

    func proposal() async throws -> (AIChoiceDraft, AssistantOperation.Choice) {
        try await activity(workBusy: true)
        try await updateWork(original, busy: true)
        XCTAssertEqual(store.target, work)
        let entry = try XCTUnwrap(AIChoiceEntry(store: store))
        let context = try XCTUnwrap(entry.context)
        XCTAssertEqual(context.source, work)
        XCTAssertEqual(context.snapshot, original)
        XCTAssertEqual(entry.label?.model, "Small")
        XCTAssertNil(entry.request)
        let draft = AIChoiceDraft(context: context, request: entry.request)
        draft.visible = true
        draft.selectProvider("openrouter")
        XCTAssertEqual(draft.modelID, "org/first")
        draft.selectModel("org/next")
        XCTAssertEqual(draft.effort, .medium)
        draft.selectEffort(.xhigh)
        let lookup = try XCTUnwrap(draft.lookup)
        lab.world.act(on: lab.peer) { peer, _ in peer.answerRequests = false }
        await draft.ask(lookup, in: store)
        await draft.ask(lookup, in: store)
        try await phone.pump("Work's proposed-model inquiry before its answer") {
            lab.extraReport?.lookingUp == lookup.query && requests.contains { $0.has("host_query") }
        }
        draft.observe(context.current(in: store))
        XCTAssertNil(draft.candidate(in: store))
        let message = try XCTUnwrap(requests.first { $0.has("host_query") })
        let query = try PickerHostQuery(request: message)
        XCTAssertEqual(query, lookup.query)
        try checkTraffic([])
        let model = try XCTUnwrap(draft.model)
        let listing = try PickerHosts(query: query, model: model, rows: [
            .init(slug: "one", name: "One", degraded: false), .init(slug: "two", name: "Two", degraded: false)
        ])
        lab.world.act(on: lab.peer) { peer, now in
            peer.stateSections["hosts"] = .object([.init("proposed", listing.json)])
            peer.answerRequests = true
            peer.answerHeldRequests(now: now)
        }
        try await phone.pump("matching host listing from Work") { lab.extraReport?.hosts == listing }
        draft.observe(context.current(in: store))
        XCTAssertEqual(draft.hostChoices, [.automatic, .company("one"), .company("two")])
        draft.selectHost(.company("two"))
        let displayed = try XCTUnwrap(draft.candidate(in: store))
        XCTAssertEqual(displayed.selection, selection)
        XCTAssertEqual(displayed.basis, original.context.basis)
        XCTAssertFalse(original.accepts(selection))
        XCTAssertTrue(original.accepts(selection, listing: listing))
        return (draft, displayed)
    }

    func checkMain() throws {
        XCTAssertEqual(store.target, main)
        let entry = try XCTUnwrap(AIChoiceEntry(store: store))
        XCTAssertEqual(entry.context?.snapshot, mainPicker)
        XCTAssertEqual(entry.label?.model, "Small")
        XCTAssertEqual(entry.label?.effort, .high)
        XCTAssertEqual(store.remote?.route.provider, mainPicker.active)
        XCTAssertEqual(store.remote?.route.model, "small")
        XCTAssertEqual(store.remote?.route.effort, "high")
        XCTAssertNil(entry.request)
        XCTAssertNil(entry.status)
        XCTAssertTrue(store.messages.isEmpty)
    }

    func deferredPick() async throws -> AIChoiceRequest {
        let (draft, displayed) = try await proposal()
        let expected = try AssistantOperation(operationID: "work-pick", computer: lab.resolved.computer,
            target: lab.resolved.entries[1].identity, revision: nil, action: .pick(displayed))
        lab.world.act(on: lab.peer) { peer, _ in peer.answerRequests = false }
        await draft.apply(displayed, in: store, operationID: expected.operationID)
        await draft.apply(displayed, in: store, operationID: "duplicate")
        XCTAssertNil(draft.rejection)
        let request = try XCTUnwrap(draft.request)
        XCTAssertEqual(request.operation, expected)
        XCTAssertEqual(request.access, draft.context.access)
        XCTAssertTrue(store.selectChat(main))
        try await phone.pump("one unanswered pick on Work with Bree selected") {
            lab.extraReport?.pending == expected && requests.contains { $0.has("operation") }
        }
        try checkMain()
        try checkTraffic([expected])
        XCTAssertNil(draft.context.reading(in: store))
        XCTAssertNil(lab.extraReport?.receipt)
        XCTAssertEqual(request.status(in: try XCTUnwrap(store.aiReport(for: work))), .sending)
        let message = try XCTUnwrap(requests.first { $0.has("operation") })
        let received = try AssistantOperation(request: message, assistant: lab.extraKey, pairing: request.access.owner.pairing)
        XCTAssertEqual(received, expected)
        XCTAssertFalse(received.routes(to: lab.resolved.computer))
        XCTAssertTrue(received.matches(original, listing: draft.listing))

        // The peer supplies a numbered pending receipt and the next picker.
        // No CLI task runs here. Leave the old provider active while busy.
        let receipt = try AssistantOperationResult(for: received, code: .pending)
        let pending = try PickerSnapshot(context: original.context, providers: original.providers, active: original.active,
            change: .init(operationID: received.operationID, status: .pending, selection: selection))
        lab.world.clock.advance(seconds: 2)
        try lab.world.act(on: lab.peer) { peer, now in
            try peer.setAIState(pending, working: true)
            peer.answerRequests = true
            try peer.finishHeldOperation(message, result: receipt, now: now)
        }
        try await phone.pump("pending receipt and rediscovery on the unselected chat") {
            lab.extraReport?.receipt == receipt && lab.extraReport?.picker == pending && lab.extraReport?.refreshing == false &&
                lab.endpoints[.additional(lab.extraKey)]?.front.remote?.stateAskedAt == lab.world.clock.current.milliseconds
        }
        try checkMain()
        let report = try XCTUnwrap(store.aiReport(for: work))
        XCTAssertNotEqual(report.access, request.access)
        XCTAssertEqual(report.access?.owner, request.access.owner)
        XCTAssertNil(report.pending)
        XCTAssertEqual(report.deferred, expected)
        XCTAssertFalse(report.retryable)
        XCTAssertEqual(request.status(in: report), .pending)
        XCTAssertTrue(store.selectChat(work))
        XCTAssertTrue(store.current?.state.isWorking == true)
        let reopened = try XCTUnwrap(AIChoiceEntry(store: store))
        XCTAssertEqual(reopened.request?.operation, expected)
        XCTAssertEqual(reopened.status, .pending)
        XCTAssertEqual(reopened.label?.model, "Small")
        XCTAssertEqual(reopened.label?.effort, .high)
        let retry = await store.sendAIIntent(.retry(operationID: expected.operationID), from: try XCTUnwrap(reopened.context))
        XCTAssertFalse(retry)
        XCTAssertTrue(store.selectChat(main))
        try checkTraffic([expected])
        return request
    }
}

extension PeerRouterTests {
    @MainActor
    private func joinedAI() async throws -> JoinedAI {
        let phone = try PeerRouterLab.Creation()
        addTeardownBlock { try await phone.lab.stopAI(main: phone.main) }
        try await phone.install(picker: true)
        _ = try await phone.create()
        let work = try await phone.join()
        await phone.ui.advance(in: phone.store)
        XCTAssertEqual(phone.store.target, work)
        XCTAssertFalse(phone.ui.hasHandoff)
        return try JoinedAI(phone, work: work)
    }

    @MainActor
    func testAIJoinedWorkDefersOneCompletePickAcrossSwitchUntilIdle() async throws {
        let ai = try await joinedAI()
        let request = try await ai.deferredPick()
        let operation = request.operation
        let pending = try XCTUnwrap(ai.lab.extraReport?.picker)
        try await ai.activity(workBusy: false)
        try await ai.updateWork(pending, busy: false)
        XCTAssertEqual(ai.lab.extraReport?.deferred, operation)
        XCTAssertEqual(request.status(in: try XCTUnwrap(ai.store.aiReport(for: ai.work))), .pending)
        try ai.checkMain()

        let basis = try PickerBasis(computer: operation.computer, target: operation.target, basis: String(repeating: "c", count: 64))
        let model = try PickerModel(id: "org/next", label: "Next", efforts: [.medium, .xhigh],
                                    defaultEffort: .medium, host: .company("two"))
        let provider = try PickerProvider(id: "openrouter", label: "OpenRouter", model: model.id, effort: .xhigh, models: [model])
        let applied = try PickerSnapshot(context: basis, providers: ai.mainPicker.providers + [provider], active: provider.id,
            change: .init(operationID: operation.operationID, status: .applied, selection: ai.selection))
        try await ai.updateWork(applied, busy: false)
        XCTAssertNil(ai.lab.extraReport?.deferred)
        XCTAssertEqual(request.status(in: try XCTUnwrap(ai.store.aiReport(for: ai.work))), .applied)
        try ai.checkMain()

        // A second delivery of the old receipt must not recreate deferred work.
        let message = try XCTUnwrap(ai.requests.first { $0.has("operation") })
        let receipt = try XCTUnwrap(ai.lab.extraReport?.receipt)
        XCTAssertEqual(receipt.code, .pending)
        let extra = try XCTUnwrap(ai.lab.endpoints[.additional(ai.lab.extraKey)])
        let position = extra.front.snapshot.storedThrough
        try ai.lab.world.act(on: ai.lab.peer) { peer, now in
            let device = try XCTUnwrap(peer.devices.first)
            try peer.deliverOperationControl(receipt.reply(to: message), to: device.key, now: now)
        }
        try await ai.phone.pump("duplicate numbered receipt consumed") { extra.front.snapshot.storedThrough == position + 1 }
        try ai.checkMain()
        XCTAssertTrue(ai.store.selectChat(ai.work))
        XCTAssertEqual(ai.store.current?.state, .idle)
        XCTAssertEqual(ai.store.remote?.route.provider, ai.selection.provider)
        XCTAssertEqual(ai.store.remote?.route.model, ai.selection.model)
        XCTAssertEqual(ai.store.remote?.route.effort, ai.selection.effort.rawValue)
        let entry = try XCTUnwrap(AIChoiceEntry(store: ai.store))
        XCTAssertEqual(entry.status, .applied)
        XCTAssertEqual(entry.context?.snapshot, applied)
        XCTAssertEqual(entry.label?.model, "Next")
        XCTAssertEqual(entry.label?.effort, .xhigh)
        XCTAssertNil(entry.request)
        let reopened = AIChoiceDraft(context: try XCTUnwrap(entry.context), request: entry.request)
        XCTAssertEqual(reopened.provider?.id, ai.selection.provider)
        XCTAssertEqual(reopened.modelID, ai.selection.model)
        XCTAssertEqual(reopened.effort, ai.selection.effort)
        XCTAssertEqual(reopened.host, ai.selection.host)
        XCTAssertNil(ai.lab.extraReport?.deferred)
        try ai.checkTraffic([operation])
    }

    @MainActor
    func testAIJoinedIncompatibleUpdatesCannotSettleWorkBeforeMatchingStaleChange() async throws {
        let ai = try await joinedAI()
        let request = try await ai.deferredPick()
        let op = request.operation
        let original = ai.original
        func reading(_ change: PickerSnapshot.Change, target: AssistantIdentity? = nil) throws -> PickerSnapshot {
            let basis = try PickerBasis(computer: op.computer, target: target ?? op.target, basis: String(repeating: "d", count: 64))
            return try PickerSnapshot(context: basis, providers: original.providers, active: original.active, change: change)
        }
        let replacement = try AssistantIdentity(id: op.target.id, generation: "later", key: ai.lab.extraKey)
        let applied = try PickerSnapshot.Change(operationID: op.operationID, status: .applied, selection: ai.selection)
        try await ai.updateWork(reading(applied, target: replacement), busy: true)
        XCTAssertNil(ai.lab.extraReport?.picker)
        XCTAssertEqual(ai.lab.extraReport?.deferred, op)
        try ai.checkMain()

        let other = try reading(.init(operationID: "other", status: .applied, selection: ai.selection))
        try await ai.updateWork(other, busy: true)
        XCTAssertEqual(ai.lab.extraReport?.picker, other)
        XCTAssertEqual(ai.lab.extraReport?.deferred, op)
        XCTAssertEqual(request.status(in: try XCTUnwrap(ai.store.aiReport(for: ai.work))), .pending)
        let wrongHost = try PickerSelection(provider: "openrouter", model: "org/next", effort: .xhigh, host: .company("one"))
        let incompatible = try reading(.init(operationID: op.operationID, status: .applied, selection: wrongHost))
        try await ai.updateWork(incompatible, busy: true)
        XCTAssertEqual(ai.lab.extraReport?.picker, incompatible)
        XCTAssertEqual(ai.lab.extraReport?.deferred, op)
        XCTAssertTrue(ai.store.selectChat(ai.work))
        XCTAssertEqual(AIChoiceEntry(store: ai.store)?.status, .unconfirmed)

        try await ai.activity(workBusy: false)
        let stale = try reading(.init(operationID: op.operationID, status: .stale, selection: ai.selection))
        try await ai.updateWork(stale, busy: false)
        XCTAssertNil(ai.lab.extraReport?.deferred)
        XCTAssertEqual(request.status(in: try XCTUnwrap(ai.store.aiReport(for: ai.work))), .stale)
        let entry = try XCTUnwrap(AIChoiceEntry(store: ai.store))
        XCTAssertEqual(entry.status, .stale)
        XCTAssertEqual(entry.label?.model, "Small")
        XCTAssertEqual(entry.context?.active, ai.original.providers.first)
        try ai.checkTraffic([op])
    }

    @MainActor
    func testAIJoinedSwitchedGestureCannotSendAndLegacyWorkShowsItsOwnRoute() async throws {
        let ai = try await joinedAI()
        let (draft, displayed) = try await ai.proposal()
        let operation = try AssistantOperation(operationID: "old-gesture", computer: ai.lab.resolved.computer,
            target: ai.original.context.target, revision: nil, action: .pick(displayed))
        XCTAssertTrue(draft.context.permits(.submit(operation), in: ai.store))
        XCTAssertTrue(ai.store.selectChat(ai.main))
        try ai.checkMain()
        XCTAssertNil(draft.context.reading(in: ai.store))
        await draft.apply(displayed, in: ai.store, operationID: operation.operationID)
        XCTAssertEqual(draft.rejection, .stale)
        XCTAssertNil(draft.request)

        // Returning to the very same reading cannot revive the gesture.
        XCTAssertTrue(ai.store.selectChat(ai.work))
        XCTAssertEqual(ai.lab.extraReport?.access, draft.context.access)
        XCTAssertEqual(ai.lab.extraReport?.hosts, draft.listing)
        let sent = await ai.store.sendAIIntent(.submit(operation), from: draft.context)
        XCTAssertFalse(sent)
        let legacy = try PickerSnapshot(context: ai.original.context, providers: ai.original.providers, active: "openrouter")
        try await ai.updateWork(legacy, busy: true, legacy: true)
        let entry = try XCTUnwrap(AIChoiceEntry(store: ai.store))
        XCTAssertEqual(entry.anchor.chat, ai.work)
        XCTAssertNil(ai.lab.extraReport?.picker)
        XCTAssertNil(entry.context)
        XCTAssertNil(entry.status)
        XCTAssertNil(entry.request)
        XCTAssertEqual(entry.label?.model, "First")
        XCTAssertEqual(entry.label?.effort, .low)
        XCTAssertTrue(ai.store.selectChat(ai.main))
        try ai.checkMain()
        try ai.checkTraffic([])
    }
}

// The model target excludes LiveLink. Project real reports into its model
// protocols here. All three hosts keep their files in one app folder.
private final class DisconnectHost: AssistantEnrollmentEndpoint, EnrollmentPeer, ComputerRemovalEndpoint {
    let slot: LinkSlot
    let front: ChatFront
    let hop: ManualHop
    var onChange: (() -> Void)?
    private(set) var attempts = 0
    private let refuses: @MainActor () -> Bool

    init(stores: LinkStores, world: TestWorld, hop: ManualHop, refuses: @escaping @MainActor () -> Bool) throws {
        guard stores.catalogAvailable else { throw TestFailure.injected }
        self.refuses = refuses
        slot = stores.slot
        self.hop = hop
        var config = PhoneHost.Configuration()
        config.runsTicker = false
        config.assistantDiscovery = true
        front = ChatFront(hop: { hop.add($0) }) { report in
            stores.host(configuration: config, factory: world.factory, clock: world.clock, report: report)
        }
        front.onChange = { [weak self] in self?.onChange?() }
    }

    private var state: PhoneHost.Snapshot { front.snapshot }
    var stateKnown: Bool { front.hasReported && !front.ended && !state.indeterminate }
    @MainActor var enrollmentFront: ChatFront? { front.ended ? nil : front }
    @MainActor var enrollmentLive: Bool {
        guard let scope = front.scope else { return false }
        return stateKnown && state.phase == .paired && state.reconciled && state.relaysUp > 0 &&
            state.device == scope.device && state.assistant == scope.assistant &&
            !state.mustErase && !state.unsettledDeletions.contains(scope.assistant)
    }
    @MainActor var enrollmentVacant: Bool {
        stateKnown && state.phase == .unpaired && !state.mustErase && state.unsettledDeletions.isEmpty &&
            state.removedWhilePairing == nil
    }
    @MainActor var pendingEnrollmentDevice: String? {
        guard stateKnown, state.phase == .pairing, state.assistant == slot.assistant?.hex else { return nil }
        return state.device
    }

    /// A refusal stands for "not now": the storage could not be read, or
    /// the app was closed before this assistant had its turn.
    @MainActor
    func remove(assistant: String, pairing: String, erase: Bool) async -> Bool {
        attempts += 1
        if refuses() { return false }
        return await front.remove(assistant: assistant, device: pairing, erase: erase)
    }

    /// "Forget this assistant", tapped for this one by itself.
    var mayForget = false
    func forget(assistantID id: String, pairing: String?) {
        guard mayForget else { XCTFail("Forgot one assistant by itself"); return }
        front.forget(assistant: id, device: pairing)
    }

    var assistants: [Assistant] {
        guard stateKnown else { return [] }
        var rows: [Assistant] = []
        if state.phase == .paired, let id = state.assistant {
            let activity = RemoteMapping.assistantState(online: state.reconciled && state.relaysUp > 0,
                offlineSince: .distantPast, status: front.remote?.state?.status, stateAt: front.remote?.stateAt)
            rows.append(Assistant(id: id, name: state.assistantName, computer: "", version: "", state: activity,
                                  unread: 0, preview: "", accent: .sage))
        }
        for chat in front.known where chat.assistant != front.scope?.assistant {
            rows.append(Assistant(id: chat.assistant, name: chat.name, computer: "", version: "", state: .disconnected,
                                  unread: 0, preview: "", accent: .sage))
        }
        return rows
    }

    func messages(for id: String) -> [ChatMessage] {
        let display = front.display(for: id)
        return (display.kept + display.live).compactMap { row in
            guard let uuid = UUID(uuidString: row.localID) else { XCTFail("Invalid chat row ID"); return nil }
            return ChatMessage(id: uuid, row.direction == .outgoing ? .user : .assistant,
                               at: Date(timeIntervalSince1970: Double(row.sentAt) / 1000), row.text)
        }
    }

    func markRead(assistantID id: String) { front.view(assistant: pairingID(for: id) == nil ? id : nil) }
    func remote(for id: String) -> RemoteView? {
        guard id == state.assistant, let report = front.remote else { return nil }
        return RemoteMapping.view(report)
    }
    func assistantOperations(for id: String) -> AssistantDesk.Report? {
        id == state.assistant ? front.remote?.operations : nil
    }
    func pairingID(for id: String) -> String? { front.pairing(with: id) }
    func chatID(for id: String) -> String? { pairingID(for: id) == nil ? nil : front.chatIdentity }
    func composerGeneration(for id: String) -> Int { front.deletions(of: id) }
    var pairingRemoved: String? { front.removal }
    var pairing: PairingWait? {
        guard stateKnown, state.phase == .pairing, let expiry = state.pairingExpires else { return nil }
        return PairingWait(name: state.assistantName, expires: Date(timeIntervalSince1970: Double(expiry)))
    }
}

// No scanner, enrollment, media or management action is expected.
extension DisconnectHost {
    func withdrawEnrollment(device: String) { XCTFail() }
    func transfer(_ target: AssistantIdentity, using access: AssistantDesk.Access,
                  to destination: EnrollmentPeer, intent: EnrollmentIntent) async -> Bool { XCTFail(); return false }
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) { XCTFail(); completion(.withdrawn) }
    func send(_ draft: Draft, to id: String) { XCTFail() }
    var notice: String? { nil }
    func dismissNotice() { XCTFail() }
    func cancelPairing() { XCTFail() }
    func dismissPairingRemoved() { XCTFail() }
    func deleteChat(assistantID: String) { XCTFail() }
    func composer(for id: String) -> ComposerState { ComposerState() }
    func compose(_ text: String, for id: String) { XCTFail() }
    func record(_ on: Bool, for id: String) { XCTFail() }
    func setFullQuality(_ on: Bool, for id: String) { XCTFail() }
    func attach(_ file: PickedFile, for id: String) { XCTFail() }
    func detach(_ fileID: UUID, for id: String) { XCTFail() }
    func sendComposed(to id: String, compressTooLarge: Bool) { XCTFail() }
    func sendRecording(_ audio: PickedFile?, to id: String, compressTooLarge: Bool, voiceOnly: Bool) { XCTFail() }
    func choose(_ choice: Choice, in messageID: UUID, assistantID: String) { XCTFail() }
    func retry(_ messageID: UUID, assistantID: String) { XCTFail() }
    func stop(assistantID: String) { XCTFail() }
    func perform(_ action: AssistantAction, assistantID: String) { XCTFail() }
    func update(_ settings: AssistantSettings, assistantID: String) { XCTFail() }
    func status(for id: String) -> StatusSnapshot { StatusSnapshot() }
    func settings(for id: String) -> AssistantSettings { AssistantSettings() }
    func providers(for id: String) -> [ProviderOption] { [] }
    func models(for id: String, providerID: String) -> [ModelOption] { [] }
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { [] }
    func relays(for id: String) -> [Relay] { [] }
    func addProvider(_ request: ProviderRequest, assistantID: String, completion: @escaping (ProviderCheck) -> Void) { XCTFail() }
    func removeProvider(_ providerID: String, assistantID: String) { XCTFail() }
    func chatGPTSignInURL(assistantID: String) -> URL { URL(string: "about:blank")! }
    func finishChatGPTSignIn(assistantID: String, completion: @escaping (ProviderCheck) -> Void) { XCTFail() }
    func rename(assistantID: String, to name: String) { XCTFail() }
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? { XCTFail(); return nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { XCTFail(); return nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
    func refreshRemote(assistantID: String) { XCTFail() }
    func hostPicker(open: Bool, assistantID: String) { XCTFail() }
    func hostRetry(assistantID: String) { XCTFail() }
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
}

/// One phone with two computers of the same name: the first with a main
/// and an extra assistant, the second with its main only. Real hosts on
/// real files, so that the app can be closed and opened again.
@MainActor
private final class DisconnectInstallation {
    typealias Router = AssistantLinkRouter
    typealias Model = ComputerDisconnectModel
    let lab: PeerRouterLab
    let other: PeerAssistant
    let otherDirectory: ComputerDirectory
    let support: URL
    let factory: LinkSlotFactory
    let slots: [LinkSlot]
    let controls = ComputerDisconnectControls()
    /// These connections answer "not now" to a removal.
    var refusing: Set<LinkSlot> = []
    var ids: [String] { [lab.mainID, lab.extraKey.hex, otherDirectory.computer.hex] }
    private var endpoints: [LinkSlot: DisconnectHost] = [:]
    private(set) var router: Router!
    private(set) var store: AppStore!
    private var presenter: ChatPresentation!
    private var histories: [[ChatRow]] = []

    init() throws {
        let lab = try PeerRouterLab()
        self.lab = lab
        let other = lab.world.addAssistant(name: "Bree")
        self.other = other
        let key = lab.world.act(on: other) { peer, _ in peer.publicKey }
        let main = try AssistantIdentity(id: "default", generation: "primary", key: key)
        otherDirectory = try ComputerDirectory(computer: key, revision: 3, name: lab.resolved.name, reason: nil,
            entries: [.init(identity: main, character: .bree, name: "Bree", state: .free)])
        slots = [.legacy, .additional(lab.extraKey), .additional(key)]
        let keys = Dictionary(uniqueKeysWithValues: slots.map { ($0.account, MemoryKeyStore()) })
        support = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        factory = LinkSlotFactory(support: support, keyStore: { account in
            if let store = keys[account] { return store }
            XCTFail("Unexpected slot")
            let unavailable = MemoryKeyStore()
            unavailable.setUnreadable(true)
            unavailable.setFailing(true)
            return unavailable
        })
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func host(_ index: Int) throws -> DisconnectHost { try XCTUnwrap(endpoints[slots[index]]) }
    var listed: Bool { FileManager.default.fileExists(atPath: factory.removals.path) }

    /// The one ordinary start of the app.
    func launch() async throws {
        let links = Router.Factory(slots: { [factory] in try factory.slots() }, open: { [unowned self] slot in
            guard endpoints[slot] == nil else { throw TestFailure.injected }
            let endpoint = try DisconnectHost(stores: factory.open(slot), world: lab.world, hop: lab.hop,
                                              refuses: { [unowned self] in refusing.contains(slot) })
            endpoints[slot] = endpoint
            return .init(link: endpoint)
        }, association: { _ in XCTFail("Unexpected scan"); throw TestFailure.injected },
        reserve: { _ in XCTFail("Unexpected reservation"); throw TestFailure.injected },
        enrollmentAssociation: { _ in XCTFail("Unexpected enrollment"); throw TestFailure.injected },
        removals: factory.removals)
        router = Router(factory: links, now: { [clock = lab.world.clock] in clock.current.seconds }, schedule: { $0() })
        for index in slots.indices {
            let endpoint = try host(index)
            await endpoint.front.host.start()
            lab.hop.run()
        }
        XCTAssertTrue(router.stateKnown, "the app did not open")
        let defaults = try XCTUnwrap(PeerRouterLab.ScanDefaults(suiteName: UUID().uuidString))
        store = AppStore(link: router, isLive: true, updateDefaults: defaults)
        presenter = ChatPresentation()
    }

    func ready(_ index: Int) -> Bool {
        let id = ids[index]
        guard let endpoint = endpoints[slots[index]], endpoint.enrollmentLive,
              router.capture(id) != nil, let report = router.assistantOperations(for: id),
              report.access != nil, !report.refreshing,
              router.assistants.first(where: { $0.id == id })?.state == .idle else { return false }
        let directory = index == 2 ? otherDirectory : lab.resolved
        return report.directory == (index == 1 ? nil : directory) && report.computer == directory.computer &&
            report.picker?.context.computer == directory.computer &&
            report.picker?.context.target == directory.entries[index == 1 ? 1 : 0].identity
    }

    // Three independent pairings. Only the authenticated directory on
    // slot zero and the extra's own picker identify them as one computer.
    func pair() async throws {
        let world = lab.world
        let directory = lab.resolved
        func advertise(_ peer: PeerAssistant, _ roster: ComputerDirectory, _ index: Int) throws {
            let context = try PickerBasis(computer: roster.computer, target: roster.entries[index].identity,
                                          basis: String(repeating: "a", count: 64))
            let picker = try PickerSnapshot(context: context, providers: [], active: nil)
            peer.stateSections["providers"] = .object([.init("picker", picker.json)])
            if index == 0 { peer.stateSections["assistants"] = .object([.init("computer", roster.json)]) }
        }
        try world.act { _, main, _ in try advertise(main, directory, 0) }
        try world.act(on: lab.peer) { work, _ in try advertise(work, directory, 1) }
        let namesake = otherDirectory
        try world.act(on: other) { peer, _ in try advertise(peer, namesake, 0) }
        _ = try factory.slots()
        _ = try factory.reserve(for: lab.extraKey)
        _ = try factory.reserve(for: otherDirectory.computer)
        try await launch()
        let offers = try [world.offer(), world.act(on: lab.peer) { try $0.offer(now: $1) },
                          world.act(on: other) { try $0.offer(now: $1) }]
        for index in slots.indices {
            let endpoint = try host(index)
            XCTAssertTrue(endpoint.enrollmentVacant)
            try await endpoint.front.host.pair(payload: offers[index])
            try await lab.wait("authenticated chat and membership") { ready(index) }
        }
        let texts = ["Main history", "Work history", "Other history"]
        try world.act { _, main, now in try main.post(texts[0], now: now) }
        try world.act(on: lab.peer) { try $0.post(texts[1], now: $1) }
        try world.act(on: other) { try $0.post(texts[2], now: $1) }
        try await lab.wait("three distinct stored messages") {
            slots.indices.allSatisfy { ready($0) && router.messages(for: ids[$0]).map(\.text) == [texts[$0]] }
        }
        histories = try slots.indices.map { try host($0).front.rows }
        XCTAssertEqual(store.pairedComputers.count, 2)
    }

    private func settings(_ index: Int) throws -> ChatPresentation.Page {
        if let page = presenter.page { presenter.dismiss(page) }
        XCTAssertTrue(store.selectChat(store.captureChat(ids[index])))
        presenter.open(.settings(nil), from: ChatOrigin(store), in: store)
        return try XCTUnwrap(presenter.page)
    }

    /// What the settings page of a chat offers.
    func action(_ index: Int) throws -> ChatPresentation.DisconnectAction? {
        presenter.computerDisconnectAction(from: try settings(index), in: store)
    }

    /// The buttons of that page, up to the confirmation.
    func choose(_ choice: Model.Disposition, from index: Int) throws -> (Model, Model.Confirmation) {
        let page = try settings(index)
        let displayed = try XCTUnwrap(presenter.computerDisconnectAction(from: page, in: store))
        controls.open(displayed, from: page, presenter: presenter, in: store, editable: true)
        let model = try XCTUnwrap(controls.model)
        XCTAssertEqual(model.state, .choosing)
        controls.choose(choice, on: model, editable: true)
        guard case .confirming(let button) = model.state else { throw TestFailure.injected }
        XCTAssertEqual(button.disposition, choice)
        XCTAssertEqual(button.computerLabel, displayed.computerLabel)
        return (model, button)
    }

    @discardableResult
    func remove(_ choice: Model.Disposition, from index: Int = 1) async throws -> Model {
        let (model, button) = try choose(choice, from: index)
        let work = Task { @MainActor [controls] in await controls.confirm(button, on: model, editable: true) }
        try await lab.wait("an answer to the removal") { model.state != .confirming(button) && model.state != .executing }
        await work.value
        controls.close()
        return model
    }

    func checkUntouched(_ index: Int, line: UInt = #line) throws {
        XCTAssertTrue(ready(index), line: line)
        XCTAssertTrue(try host(index).front.rows == histories[index], line: line)
        XCTAssertEqual(try host(index).attempts, 0, line: line)
    }

    func checkKept(_ index: Int, line: UInt = #line) throws {
        XCTAssertNil(router.capture(ids[index]), line: line)
        XCTAssertTrue(store.selectChat(store.captureChat(ids[index])), line: line)
        XCTAssertEqual(store.current?.state.isDisconnected, true, line: line)
        XCTAssertEqual(store.messages.map(\.text), histories[index].map(\.text), line: line)
    }

    func checkErased(_ index: Int, line: UInt = #line) throws {
        XCTAssertNil(router.capture(ids[index]), line: line)
        XCTAssertNil(store.captureChat(ids[index]), line: line)
        XCTAssertTrue(try host(index).front.known.isEmpty, line: line)
    }

    /// Only while the app is closed: a separate connection to the chat.
    func chat(_ index: Int) throws -> any ChatStore { try factory.open(slots[index]).chat }
    func stored(_ index: Int) throws -> [ChatRow] {
        guard case .value(let rows) = try chat(index).rows(of: ids[index]) else { throw TestFailure.injected }
        return rows
    }

    func close() async throws {
        controls.close()
        router?.onChange = nil
        router?.background()
        presenter = nil
        store = nil
        for endpoint in endpoints.values {
            let stopped = await withCheckedContinuation { (reply: CheckedContinuation<Bool, Never>) in
                endpoint.front.onHost { host in reply.resume(returning: await host.stopForReopen()) }
            }
            guard stopped else { throw TestFailure.injected }
        }
        lab.hop.run()
        endpoints.removeAll()
        router = nil
        lab.world.settle()
        XCTAssertEqual(lab.world.connections, 0)
        lab.world.clock.advance(seconds: 2)
    }

    func finish() async throws {
        try await close()
        let work = lab.peer, namesake = other
        lab.world.act { _, main, _ in
            main.stop()
            work.stop()
            namesake.stop()
        }
        try FileManager.default.removeItem(at: support)
    }
}

/// "Remove this computer", from the settings page down to the files.
extension PeerRouterTests {
    @MainActor
    private func disconnectInstallation() async throws -> DisconnectInstallation {
        let phone = try DisconnectInstallation()
        addTeardownBlock { try await phone.finish() }
        try await phone.pair()
        return phone
    }

    @MainActor
    func testRemoveComputerKeepsItsChatsReadableAndLeavesTheOtherComputer() async throws {
        let phone = try await disconnectInstallation()
        let ordinal = phone.ids[0] < phone.ids[2] ? 1 : 2
        XCTAssertEqual(try phone.action(1)?.computerLabel, "Desktop · \(ordinal)")
        XCTAssertEqual(try phone.action(0), try phone.action(1))
        XCTAssertNil(try phone.action(2), "\"Forget\" is enough for an assistant alone on its computer")

        // A question that was closed confirms nothing.
        let (dismissed, stale) = try phone.choose(.erase, from: 0)
        XCTAssertEqual(dismissed.chatCount, 2)
        phone.controls.dismiss(dismissed, at: .confirming(stale))
        XCTAssertNil(phone.controls.model)
        await phone.controls.confirm(stale, on: dismissed, editable: true)
        for index in phone.slots.indices { try phone.checkUntouched(index) }

        let model = try await phone.remove(.keep)
        XCTAssertEqual(model.state, .kept)
        try phone.checkKept(0)
        try phone.checkKept(1)
        try phone.checkUntouched(2)
        XCTAssertFalse(phone.listed)

        try await phone.close()
        try await phone.launch()
        try await phone.lab.wait("the other computer again") { phone.ready(2) }
        try phone.checkKept(0)
        try phone.checkKept(1)
        try phone.checkUntouched(2)
    }

    /// What used to lock the app out: after a removal, one leftover
    /// temporary file or a chat deletion that was not finished.
    @MainActor
    func testAfterARemovalTheAppOpensOrdinarilyAndFinishesWhatWasInterrupted() async throws {
        let phone = try await disconnectInstallation()
        let model = try await phone.remove(.keep, from: 0)
        XCTAssertEqual(model.state, .kept)
        try await phone.close()

        try phone.chat(1).owe(assistant: phone.ids[1])
        let root = phone.support.appendingPathComponent("Link", isDirectory: true)
        let app = root.appendingPathComponent("slot-0", isDirectory: true).appendingPathComponent(LinkFile.app.rawValue)
        let leftovers = [app, phone.factory.removals].map {
            $0.deletingLastPathComponent().appendingPathComponent(
                DurableFile.temporaryPrefix(of: $0) + UUID().uuidString + DurableFile.temporarySuffix)
        }
        for url in leftovers { try Data("part of a file".utf8).write(to: url) }

        try await phone.launch()
        try await phone.lab.wait("the other computer and the owed deletion") {
            phone.ready(2) && (try? phone.host(1).front.known.isEmpty) == true
        }
        for url in leftovers { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
        try phone.checkKept(0)
        try phone.checkErased(1)
        try phone.checkUntouched(2)
        try await phone.close()
        XCTAssertEqual(try phone.stored(0).count, 1)
        XCTAssertTrue(try phone.stored(1).isEmpty)
    }

    @MainActor
    func testARemovalClosedBetweenTwoAssistantsGoesOnAtTheNextStart() async throws {
        let phone = try await disconnectInstallation()
        phone.refusing = [.legacy]
        let model = try await phone.remove(.erase)
        XCTAssertEqual(model.state, .unconfirmed)
        try phone.checkErased(1)
        XCTAssertNotNil(phone.router.capture(phone.ids[0]))
        XCTAssertTrue(phone.listed)

        // Still not possible: the app opens, and does not connect the
        // removed assistant again although its main still lists it.
        try await phone.close()
        try await phone.launch()
        phone.router.observeEnrollment(firstKeys: true, using: phone.lab.installedWake)
        try await phone.lab.wait("the main and the other computer") { phone.ready(0) && phone.ready(2) }
        XCTAssertNil(phone.lab.scheduledDelay)
        XCTAssertTrue(phone.listed)

        try await phone.close()
        phone.refusing = []
        try await phone.launch()
        try await phone.lab.wait("the rest of the removal") {
            phone.router.capture(phone.ids[0]) == nil && !phone.listed && phone.ready(2)
        }
        try phone.checkErased(0)
        try phone.checkErased(1)
        try phone.checkUntouched(2)
        XCTAssertTrue(phone.router.removals.entries.isEmpty)
        try await phone.close()
        XCTAssertTrue(try phone.stored(0).isEmpty)
        XCTAssertTrue(try phone.stored(1).isEmpty)
    }

    /// The user scans the computer's code again while one of its assistants
    /// is still to be removed: that one stays, with its chat.
    @MainActor
    func testScanningTheComputerAgainEndsTheRestOfItsRemoval() async throws {
        let phone = try await disconnectInstallation()
        phone.refusing = [phone.slots[1]]
        let model = try await phone.remove(.erase, from: 0)
        XCTAssertEqual(model.state, .unconfirmed)
        try phone.checkErased(0)
        XCTAssertTrue(phone.listed)

        let kept = phone.router.pairingID(for: phone.ids[1])
        XCTAssertNotNil(kept)
        try await phone.host(0).front.host.pair(payload: phone.lab.world.offer())
        try await phone.lab.wait("the scanned computer") { phone.ready(0) }
        XCTAssertFalse(phone.listed)
        XCTAssertTrue(phone.router.removals.entries.isEmpty)

        let attempts = try phone.host(1).attempts
        phone.refusing = []
        phone.router.foreground()
        try await phone.lab.wait("both of its assistants") { phone.ready(0) && phone.ready(1) }
        XCTAssertEqual(try phone.host(1).attempts, attempts)
        XCTAssertEqual(phone.router.pairingID(for: phone.ids[1]), kept)
        XCTAssertEqual(phone.router.messages(for: phone.ids[1]).map(\.text), ["Work history"])
        try phone.checkUntouched(2)
    }

    /// The later choice counts: "Forget this assistant" keeps the chat of
    /// one that a removal with its chats has not reached yet.
    @MainActor
    func testForgettingAnAssistantThatIsStillToBeRemovedKeepsItsChat() async throws {
        let phone = try await disconnectInstallation()
        phone.refusing = [phone.slots[1]]
        let model = try await phone.remove(.erase, from: 0)
        XCTAssertEqual(model.state, .unconfirmed)

        try phone.host(1).mayForget = true
        phone.router.forget(assistantID: phone.ids[1], pairing: phone.router.pairingID(for: phone.ids[1]))
        try await phone.lab.wait("the end of its pairing") { phone.router.capture(phone.ids[1]) == nil }
        phone.refusing = []
        phone.router.foreground()
        try await phone.lab.wait("the end of the removal") { !phone.listed }
        try phone.checkErased(0)
        try phone.checkKept(1)
        try phone.checkUntouched(2)
    }

    /// After a restart the phone has asked nobody yet. With two computers,
    /// "Not reachable" without a name would say nothing.
    @MainActor
    func testComputersThatAreOffKeepTheirNamesAndAssistantsAfterARestart() async throws {
        let phone = try await disconnectInstallation()
        let owner = try XCTUnwrap(phone.router.assistantOperations(for: phone.ids[0])?.access?.owner)
        func panel() -> AssistantPanel {
            AssistantPanel(assistants: phone.store.assistants, selected: phone.store.target, computers: phone.store.pairedComputers)
        }
        func saved() throws -> ComputerDirectory? {
            try XCTUnwrap(phone.chat(0).assistantOperations).assistantJournal(owner).known
        }
        XCTAssertTrue(phone.store.selectChat(phone.store.captureChat(phone.ids[1])))
        let before = panel()
        try await phone.close()
        XCTAssertEqual(try saved()?.name, "Desktop")

        phone.lab.world.setOffline(true)
        try await phone.launch()
        try await phone.lab.wait("the saved lists") { phone.store.pairedComputers.count == 2 }
        XCTAssertTrue(phone.store.selectChat(phone.store.captureChat(phone.ids[1])))
        let after = panel()
        XCTAssertEqual(after.sections.map(\.id), before.sections.map(\.id))
        XCTAssertEqual(after.sections.map(\.name), before.sections.map(\.name))
        XCTAssertEqual(after.subtitle, before.subtitle)
        XCTAssertNotNil(after.subtitle)
        for (now, then) in zip(after.sections, before.sections) {
            XCTAssertEqual(now.rows.map(\.name), then.rows.map(\.name))
            XCTAssertEqual(now.rows.map(\.portrait), then.rows.map(\.portrait))
            XCTAssertTrue(now.unreachable && now.creation == nil && now.rows.allSatisfy { $0.state == .unreachable })
        }
        XCTAssertNil(phone.router.assistantOperations(for: phone.ids[0])?.directory, "an old list was taken for an answer")

        let model = try await phone.remove(.keep)
        XCTAssertEqual(model.state, .kept)
        XCTAssertEqual(phone.store.pairedComputers.map(\.main.assistant), [phone.ids[2]])
        try await phone.close()
        XCTAssertNil(try saved())
    }

    @MainActor
    func testAComputerThatIsOffCanBeRemoved() async throws {
        let phone = try await disconnectInstallation()
        try await phone.close()
        phone.lab.world.setOffline(true)
        try await phone.launch()
        try await phone.lab.wait("the saved membership") {
            phone.router.removableComputer(of: phone.ids[1]) == phone.lab.resolved.computer &&
                phone.router.removableComputer(of: phone.ids[0]) == phone.lab.resolved.computer
        }
        let ordinal = phone.ids[0] < phone.ids[2] ? 1 : 2
        XCTAssertEqual(try phone.action(1)?.computerLabel, "Desktop · \(ordinal)")
        let model = try await phone.remove(.keep)
        XCTAssertEqual(model.chatCount, 2)
        XCTAssertEqual(model.state, .kept)
        try phone.checkKept(0)
        try phone.checkKept(1)
        XCTAssertNotNil(phone.router.capture(phone.ids[2]))

        try await phone.close()
        phone.lab.world.setOffline(false)
        try await phone.launch()
        try await phone.lab.wait("the other computer again") { phone.ready(2) }
        try phone.checkKept(0)
        try phone.checkKept(1)
        try phone.checkUntouched(2)
    }

    @MainActor
    func testARequestThatCannotBeSavedRemovesNothing() async throws {
        let phone = try await disconnectInstallation()
        let root = phone.factory.removals.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
        let model = try await phone.remove(.erase)
        XCTAssertEqual(model.state, .refused)
        XCTAssertTrue(phone.router.removals.entries.isEmpty)
        for index in phone.slots.indices { try phone.checkUntouched(index) }
    }

    /// The list has no say in whether the app opens.
    @MainActor
    func testAListThatCannotBeReadOnlyHoldsBackNewConnections() async throws {
        let phone = try await disconnectInstallation()
        let list = phone.factory.removals
        try await phone.close()
        try FileManager.default.createDirectory(at: list, withIntermediateDirectories: false)
        try await phone.launch()
        try await phone.lab.wait("every connection") { phone.slots.indices.allSatisfy { phone.ready($0) } }
        XCTAssertNil(try phone.action(0))
        XCTAssertFalse(phone.router.permitsEnrollment(from: phone.ids[0]))

        try FileManager.default.removeItem(at: list)
        phone.router.foreground()
        XCTAssertTrue(phone.router.permitsEnrollment(from: phone.ids[0]))
        XCTAssertNotNil(try phone.action(0))

        try await phone.close()
        try Data("not a list".utf8).write(to: list)
        try await phone.launch()
        try await phone.lab.wait("every connection") { phone.slots.indices.allSatisfy { phone.ready($0) } }
        XCTAssertNotNil(try phone.action(0))
        for index in phone.slots.indices { try phone.checkUntouched(index) }
    }
}
