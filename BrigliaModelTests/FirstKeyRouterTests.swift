import BrigliaLink
import Foundation
import XCTest

private func key(_ n: Int) -> LinkPublicKey {
    try! LinkSecretKey(bytes: Array(repeating: 0, count: 31) + [UInt8(n)]).publicKey
}

private func roster(_ extras: [Int?] = [nil], main: Int = 1, revision: Int64 = 1,
                    states: [ComputerDirectory.State] = [], generation: String = "row") -> ComputerDirectory {
    let rows = ([Optional(main)] + extras).enumerated().map { index, value in
        let identity = try! AssistantIdentity(id: index == 0 ? "default" : "work-\(index)",
                                              generation: index == 0 ? "main" : "\(generation)-\(index)",
                                              key: value.map(key))
        return try! ComputerDirectory.Entry(identity: identity, character: AssistantCharacter.allCases[index],
            name: "Same \(index)", state: index > 0 && index <= states.count ? states[index - 1] : .free)
    }
    return try! ComputerDirectory(computer: key(main), revision: revision, name: "Same",
                                  reason: rows.count == 8 ? .full : nil, entries: rows)
}

/// The model target has no peer. Simulate only the issuer's public reports,
/// resolver calls and transfer outcome. No transport, secrets or grant codec.
private class FirstPeer: FirstKeyFixture, ComputerRemovalEndpoint {
    let slot: LinkSlot
    weak var lab: FirstLab?
    var onChange: (() -> Void)?
    var stateKnown = true
    var assistants: [Assistant] = []
    var scope: ChatScope?
    var report = AssistantDesk.Report()
    private var isLive = false
    @MainActor var enrollmentLive: Bool {
        get { isLive }
        set { isLive = newValue }
    }
    var blocked = false
    var enrollmentVacant: Bool { stateKnown && !blocked && assistants.isEmpty && pairing == nil }
    var pendingEnrollmentDevice: String?
    var pairing: PairingWait?
    var pairingRemoved: String?
    var notice: String?
    var withdrawals: [String] = []
    var refreshes = 0
    /// As the store of a computer's first assistant keeps it, by pairing.
    var noted: [String: Set<String>] = [:]
    var connectedAssistants: Set<String>? { scope.map { noted[$0.device] ?? [] } }
    @MainActor func keepDraft() async -> Bool { true }
    func noteConnected(_ assistant: AssistantIdentity, computer: LinkPublicKey, device: String) {
        if let key = assistant.key { noted[device, default: []].insert(key.hex) }
    }

    init(_ slot: LinkSlot) { self.slot = slot }

    @MainActor
    func connect(_ number: Int, listing: ComputerDirectory? = nil, device: Int = 200, epoch: Int64 = 1) {
        let id = key(number).hex
        let owner = ChatScope(assistant: id, device: key(device).hex, wipe: 0)
        scope = owner
        enrollmentLive = true
        pendingEnrollmentDevice = nil
        pairing = nil
        assistants = [Assistant(id: id, name: "Same", computer: "Same", version: "", state: .idle,
                                unread: 0, preview: "", accent: .sage)]
        var desk = AssistantDesk()
        desk.restore(AssistantJournal(owner: .init(scope: owner, pairing: epoch)))
        desk.refresh()
        report = desk.report
        report.refreshing = false
        report.directory = listing
        onChange?()
    }

    @MainActor
    func wait(_ device: Int = 201) {
        pendingEnrollmentDevice = key(device).hex
        pairing = PairingWait(name: "Same", expires: Date(timeIntervalSince1970: 160))
        onChange?()
    }

    func withdrawEnrollment(device: String) {
        XCTAssertEqual(pendingEnrollmentDevice, device)
        withdrawals.append(device)
        pendingEnrollmentDevice = nil
        pairing = nil
        onChange?()
    }

    @MainActor
    func issue(_ target: AssistantIdentity, using access: AssistantDesk.Access, intent: EnrollmentIntent,
               resolve: @MainActor (AssistantOperationResult) async -> AssistantLinkRouter.FirstKeyRoute?) async -> Bool {
        guard let lab, let directory = report.directory else { XCTFail(); return false }
        XCTAssertEqual(report.access, access)
        XCTAssertNil(target.key)
        XCTAssertFalse(intent.cancelled)
        lab.attempts.append(target)
        lab.intents.append(intent)
        let row = lab.rows > 0 ? directory.entries.firstIndex { $0.identity == target } : nil
        let number = row.map { $0 + 1 } ?? lab.resolved
        let device = row.map { 210 + $0 } ?? 201
        let operation = try! AssistantOperation(operationID: "attempt-\(lab.attempts.count)", computer: directory.computer,
            target: target, revision: directory.revision, action: .enroll(device: key(device)))
        let identity = try! AssistantIdentity(id: target.id, generation: target.generation, key: key(number))
        let receipt = try! AssistantOperationResult(for: operation, code: .applied, resolved: identity, revision: directory.revision)
        if let row {
            // Like the computer: it refuses a request made from an older
            // list, and a new key changes the list.
            guard directory.revision == lab.listing.revision else {
                report.enrollmentResult = try! AssistantOperationResult(for: operation, code: .stale)
                onChange?()
                return false
            }
            lab.made.insert(row)
            if lab.lost.remove(row) != nil { return false }
        }
        report.enrolling = target
        report.enrollmentResult = lab.receipt ? receipt : nil
        onChange?()
        var delayed = false
        defer {
            if !delayed, report.access == access, report.enrolling == target { report.enrolling = nil; onChange?() }
        }
        await lab.beforeResolve?()
        guard lab.receipt, lab.grant else { return false }
        let result = lab.substitute ?? receipt
        if lab.substitute != nil { report.enrollmentResult = result; onChange?() }
        guard let route = await resolve(result), let extra = route.peer as? FirstPeer else { return false }
        lab.selections += 1
        guard route.isCurrent() else { return false }
        await lab.duringDrain?(extra)
        guard route.isCurrent() else { return false }
        lab.redemptions += 1
        if lab.pending { extra.wait(device) }
        else { extra.connect(number, device: device) }
        if lab.delayPin {
            delayed = route.isCurrent()
            return delayed
        }
        report.directory = nil
        report.enrolling = nil
        onChange?()
        lab.afterPin?(extra)
        return route.isCurrent()
    }

    @MainActor
    func transfer(_ target: AssistantIdentity, using access: AssistantDesk.Access,
                  to destination: EnrollmentPeer, intent: EnrollmentIntent) async -> Bool {
        guard let lab, let extra = destination as? FirstPeer, let id = target.key,
              let number = (1...16).first(where: { key($0) == id }) else { XCTFail(); return false }
        lab.keyed.append(id)
        extra.connect(number, device: 202)
        return true
    }

    func assistantOperations(for id: String) -> AssistantDesk.Report? { scope?.assistant == id ? report : nil }
    @MainActor
    func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access) async -> Bool {
        guard case .refresh = intent, access == report.access else { XCTFail(); return false }
        refreshes += 1
        lab?.refresh?(self)
        return true
    }
    func pairingID(for id: String) -> String? { scope?.assistant == id ? scope?.device : nil }
    func chatID(for id: String) -> String? { scope?.assistant == id ? scope.map(ChatFront.identity) : nil }
    func composerGeneration(for id: String) -> Int { 0 }
    func forget(assistantID: String, pairing: String?) {
        scope = nil
        isLive = false
        assistants[0].state = .disconnected
        onChange?()
    }
    @MainActor
    func remove(assistant: String, pairing: String, erase: Bool) async -> Bool {
        if scope?.assistant == assistant, scope?.device == pairing { forget(assistantID: assistant, pairing: pairing) }
        return true
    }
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) { XCTFail(); completion(.withdrawn) }
    func cancelPairing() { XCTFail() }
    func dismissPairingRemoved() {}
    func dismissNotice() {}
    func deleteChat(assistantID: String) { XCTFail() }
    func messages(for id: String) -> [ChatMessage] { [] }
    func markRead(assistantID: String) {}
    func composer(for id: String) -> ComposerState { ComposerState() }
    func compose(_ text: String, for id: String) {}
    func record(_ on: Bool, for id: String) {}
    func setFullQuality(_ on: Bool, for id: String) {}
    func attach(_ file: PickedFile, for id: String) {}
    func detach(_ fileID: UUID, for id: String) {}
    func sendComposed(to id: String, compressTooLarge: Bool) {}
    func sendRecording(_ audio: PickedFile?, to id: String, compressTooLarge: Bool, voiceOnly: Bool) {}
    func send(_ draft: Draft, to id: String) { XCTFail() }
    func choose(_ choice: Choice, in messageID: UUID, assistantID: String) {}
    func retry(_ messageID: UUID, assistantID: String) {}
    func stop(assistantID: String) {}
    func perform(_ action: AssistantAction, assistantID: String) {}
    func update(_ settings: AssistantSettings, assistantID: String) {}
    func status(for id: String) -> StatusSnapshot { StatusSnapshot() }
    func settings(for id: String) -> AssistantSettings { AssistantSettings() }
    func providers(for id: String) -> [ProviderOption] { [] }
    func models(for id: String, providerID: String) -> [ModelOption] { [] }
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { [] }
    func relays(for id: String) -> [Relay] { [] }
    func addProvider(_ request: ProviderRequest, assistantID: String, completion: @escaping (ProviderCheck) -> Void) {}
    func removeProvider(_ providerID: String, assistantID: String) {}
    func chatGPTSignInURL(assistantID: String) -> URL { URL(string: "about:blank")! }
    func finishChatGPTSignIn(assistantID: String, completion: @escaping (ProviderCheck) -> Void) {}
    func rename(assistantID: String, to name: String) {}
    func remote(for id: String) -> RemoteView? { RemoteView() }
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? { nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? { nil }
    func refreshRemote(assistantID: String) {}
    func hostPicker(open: Bool, assistantID: String) {}
    func hostRetry(assistantID: String) {}
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? { nil }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { nil }
}

/// An unstarted real ChatFront must reject the synthetic reading before
/// consulting the resolver, even when the model endpoint claims authority.
private final class UnstartedMain: FirstPeer, AssistantEnrollmentEndpoint {
    private final class NoKeys: PhoneKeyStore {
        func load() -> Stored<LinkSecretKey> { XCTFail(); return .unreadable }
        func save(_ value: LinkSecretKey) throws { XCTFail() }
        func delete() throws { XCTFail() }
    }
    private struct NoSockets: RelaySocketFactory {
        func open(_ address: RelayAddress, deliver: @escaping @Sendable (SocketEvent) -> Bool) -> RelaySocket {
            fatalError("Unexpected socket request")
        }
    }

    let enrollmentFront: ChatFront?
    init() throws {
        let url = try XCTUnwrap(URL(string: "%3Amemory%3A"))
        guard url.path == ":memory:" else { throw LinkSlotFactory.Failure.unavailable }
        enrollmentFront = ChatFront { report in
            PhoneHost(keys: NoKeys(), storage: UnavailableLinkStorage(), chat: SQLiteChatStore(url: url),
                      factory: NoSockets(), report: report)
        }
        super.init(.legacy)
    }
}

@MainActor
private final class FirstLab {
    typealias Router = AssistantLinkRouter
    typealias Fire = @MainActor () async -> Void
    let main: FirstPeer
    var catalog: [LinkSlot] = [.legacy]
    var peers: [LinkPublicKey: FirstPeer] = [:]
    var now: Int64 = 100
    var wake: (id: Int, at: Int64, fire: Fire)?
    var scheduled = 0
    var reservations: [LinkPublicKey] = []
    var opened: [LinkSlot] = []
    var attempts: [AssistantIdentity] = []
    var intents: [EnrollmentIntent] = []
    var keyed: [LinkPublicKey] = []
    var selections = 0
    var redemptions = 0
    var receipt = true
    var grant = true
    var resolved = 2
    var pending = true
    var delayPin = false
    var substitute: AssistantOperationResult?
    var beforeResolve: (@MainActor () async -> Void)?
    var duringDrain: (@MainActor (FirstPeer) async -> Void)?
    var afterPin: ((FirstPeer) -> Void)?
    var refresh: ((FirstPeer) -> Void)?
    var association: ((LinkPublicKey) throws -> LinkSlot?)?
    var onReserve: (() throws -> Void)?
    var onOpen: ((FirstPeer) throws -> Void)?
    var router: Router!
    let removals = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    // A computer with several new assistants: which rows have a key by now,
    // which are off, and whose answer gets lost once.
    var rows = 0
    var made: Set<Int> = []
    var off: Set<Int> = []
    var lost: Set<Int> = []
    /// Until then they are still starting.
    var readyAt: Int64 = 0
    var listing: ComputerDirectory {
        roster((1...rows).map { made.contains($0) ? $0 + 1 : nil }, revision: Int64(1 + made.count),
               states: (1...rows).map { now < readyAt ? .unknown : off.contains($0) ? .off : .free })
    }
    var connected: [Int] { (1...rows).filter { router.capture(key($0 + 1).hex) != nil } }

    init(_ directory: ComputerDirectory = roster(), endpoint: FirstPeer = FirstPeer(.legacy)) {
        main = endpoint
        main.lab = self
        main.connect(1, listing: directory)
    }

    convenience init(new rows: Int, off: Set<Int> = [], lost: Set<Int> = []) {
        self.init()
        self.rows = rows
        self.off = off
        self.lost = lost
        pending = false
        refresh = { [unowned self] peer in peer.connect(1, listing: listing) }
        main.connect(1, listing: listing)
    }

    deinit { try? FileManager.default.removeItem(at: removals) }

    @discardableResult
    func install(_ id: LinkPublicKey, as slot: LinkSlot? = nil) -> FirstPeer {
        let peer = FirstPeer(slot ?? .additional(id))
        peer.lab = self
        peers[id] = peer
        catalog.append(.additional(id))
        return peer
    }

    private func open(_ slot: LinkSlot) throws -> Router.Endpoint {
        opened.append(slot)
        let link: FirstPeer
        if let id = slot.assistant {
            link = try XCTUnwrap(peers[id])
            try onOpen?(link)
        } else { link = main }
        return .init(link: link)
    }

    private func lookup(_ id: LinkPublicKey) throws -> LinkSlot? {
        if let association { return try association(id) }
        return peers[id] == nil ? nil : .additional(id)
    }

    private func reserve(_ id: LinkPublicKey) throws -> LinkSlot {
        XCTAssertNil(peers[id])
        reservations.append(id)
        install(id)
        try onReserve?()
        return .additional(id)
    }

    func start(_ enabled: Bool = true) {
        let factory = Router.Factory(slots: { [unowned self] in catalog },
            open: { [unowned self] in try open($0) }, association: { [unowned self] in try lookup($0) },
            reserve: { [unowned self] in try reserve($0) },
            enrollmentAssociation: { [unowned self] in try lookup($0) }, removals: removals)
        router = Router(factory: factory, now: { [unowned self] in now },
                        consent: { _ in XCTFail(); return false }, schedule: { $0() })
        observe(enabled)
    }

    func observe(_ enabled: Bool) {
        router.observeEnrollment(firstKeys: enabled) { [unowned self] seconds, fire in
            XCTAssertNil(wake)
            scheduled += 1
            let id = scheduled
            wake = (id, now + seconds, fire)
            return { [weak self] in if self?.wake?.id == id { self?.wake = nil } }
        }
    }

    func step(_ advance: Int64 = 0) async throws {
        now += advance
        let turn = try XCTUnwrap(wake)
        XCTAssertEqual(turn.at, now)
        wake = nil
        await turn.fire()
    }

    /// Follows every alarm, whatever the time, until `done`.
    func follow(until done: () -> Bool) async throws {
        for _ in 0..<40 where !done() { try await step(try XCTUnwrap(wake).at - now) }
        XCTAssertTrue(done())
    }
}

final class FirstKeyRouterTests: XCTestCase {
    @MainActor
    func testFirstRouterSyntheticPinRefreshAndPendingSettlement() async throws {
        for revision: Int64 in [1, 2] {
            let lab = FirstLab(roster([nil, 3], states: [.working]))
            lab.refresh = { peer in peer.connect(1, listing: roster([2, 3], revision: revision)) }
            lab.start()
            let main = try XCTUnwrap(lab.router.capture(key(1).hex))
            lab.beforeResolve = { [unowned lab] in
                XCTAssertTrue(lab.reservations.isEmpty)
                XCTAssertEqual(lab.opened, [.legacy])
                XCTAssertNil(lab.wake)
                let other = roster([nil, 3]).entries[2].identity
                let accepted = await lab.router.enrollAssistant(other, using: lab.main.report.access!)
                XCTAssertFalse(accepted)
            }
            lab.afterPin = { [unowned lab] _ in
                XCTAssertNil(lab.main.report.directory)
                XCTAssertFalse(lab.intents[0].cancelled)
                XCTAssertNil(lab.router.pairing)
            }
            lab.main.onChange?()
            try await lab.step()
            XCTAssertEqual(lab.reservations, [key(2)])
            XCTAssertEqual(lab.main.refreshes, 1)
            XCTAssertEqual(lab.redemptions, 1)
            XCTAssertNil(lab.router.capture(key(2).hex))
            XCTAssertNil(lab.router.pairing)
            let extra = try XCTUnwrap(lab.peers[key(2)])
            XCTAssertNotNil(extra.pairing)
            try await lab.step()
            XCTAssertEqual(lab.keyed, [key(3)])
            XCTAssertEqual(lab.wake?.at, 160)
            extra.connect(2, device: 201)
            XCTAssertNotNil(lab.router.capture(key(2).hex))
            XCTAssertEqual(lab.router.capture(key(1).hex), main)
            XCTAssertTrue(extra.withdrawals.isEmpty)
            XCTAssertNil(lab.wake)
        }
    }

    /// An older Briglia answers without any list. It is not asked again and
    /// again: only one that has given its list before is.
    @MainActor
    func testComputerThatNeverGaveAListIsNotAskedAgain() {
        let lab = FirstLab()
        lab.main.connect(1)
        lab.start()
        XCTAssertNil(lab.wake)
        lab.main.connect(1, epoch: 2)
        XCTAssertNil(lab.wake)
        XCTAssertEqual(lab.main.refreshes, 0)
    }

    @MainActor
    func testFirstRouterSyntheticConnectedWhileReturning() async throws {
        let lab = FirstLab()
        lab.pending = false
        lab.start()
        try await lab.step()
        XCTAssertEqual(lab.main.refreshes, 1)
        XCTAssertNotNil(lab.router.capture(key(2).hex))
        XCTAssertNil(lab.wake)
    }

    @MainActor
    func testFirstRouterSuccessfulReturnAheadOfPinReportStillInquiresOnce() async throws {
        let lab = FirstLab()
        lab.delayPin = true
        lab.refresh = { peer in peer.connect(1, listing: roster([2], revision: 2)) }
        lab.start()
        try await lab.step()
        let extra = try XCTUnwrap(lab.peers[key(2)])
        XCTAssertEqual(lab.main.refreshes, 1)
        XCTAssertTrue(extra.withdrawals.isEmpty)
        XCTAssertNotNil(extra.pairing)
        XCTAssertEqual(lab.wake?.at, 160)
    }

    @MainActor
    func testFirstRouterFailedDrainRetriesWithFreshIntentAndSameVacantSlot() async throws {
        let lab = FirstLab()
        lab.duringDrain = { [unowned lab] _ in lab.association = { _ in .legacy } }
        lab.start()
        try await lab.step()
        XCTAssertEqual(lab.redemptions, 0)
        lab.duringDrain = nil
        lab.association = nil
        try await lab.step(5)
        XCTAssertEqual(lab.redemptions, 1)
        XCTAssertEqual(lab.intents.count, 2)
        XCTAssertEqual(Set(lab.intents.map(ObjectIdentifier.init)).count, 2)
        XCTAssertEqual(lab.reservations, [key(2)])
        XCTAssertEqual(lab.opened, [.legacy, .additional(key(2))])
    }

    @MainActor
    func testFirstRouterRealUnstartedChatFrontRejectsSyntheticAuthority() async throws {
        let lab = FirstLab(endpoint: try UnstartedMain())
        lab.start()
        try await lab.step()
        XCTAssertTrue(lab.attempts.isEmpty)
        XCTAssertTrue(lab.reservations.isEmpty)
        XCTAssertEqual(lab.wake?.at, 105)
    }

    @MainActor
    func testFirstRouterOptInIsSeparateAndDirectUnkeyedRequestStillFails() async throws {
        let lab = FirstLab(roster([nil, 3]))
        lab.start(false)
        lab.observe(true)
        try await lab.step()
        XCTAssertEqual(lab.keyed, [key(3)])
        XCTAssertEqual(lab.wake?.at, 102)
        let target = roster().entries[1].identity
        let admitted = await lab.router.enrollAssistant(target, using: lab.main.report.access!)
        XCTAssertFalse(admitted)
        XCTAssertTrue(lab.attempts.isEmpty)
        XCTAssertEqual(lab.reservations, [key(3)])
    }

    /// One scan of a computer with two new assistants. The computer does not
    /// answer the first request for its list in between.
    @MainActor
    func testFirstRouterTwoNewAssistantsConnectOneAfterTheOther() async throws {
        let lab = FirstLab(new: 2)
        let answer = lab.refresh
        lab.refresh = nil
        lab.start()
        try await lab.step()
        XCTAssertEqual(lab.connected, [1])
        XCTAssertNil(lab.main.report.directory)
        XCTAssertEqual(lab.wake?.at, 102)
        lab.refresh = answer
        try await lab.step(2)
        XCTAssertEqual(lab.wake?.at, lab.now)
        try await lab.step()
        XCTAssertEqual(lab.connected, [1, 2])
        XCTAssertEqual(lab.attempts.map(\.generation), ["row-1", "row-2"])
        XCTAssertEqual(lab.reservations, [key(2), key(3)])
        XCTAssertTrue(lab.keyed.isEmpty)
        XCTAssertNil(lab.wake)
    }

    /// The third is off and the answer for the fifth gets lost after the
    /// computer made its key. Neither holds up the others, and nobody gets
    /// two connections.
    @MainActor
    func testFirstRouterSevenNewAssistantsWithOneOffAndOneInterrupted() async throws {
        let lab = FirstLab(new: 7, off: [3], lost: [5])
        lab.start()
        for _ in 0..<4 { try await lab.step() }
        XCTAssertEqual(lab.attempts.map(\.generation), ["row-1", "row-2", "row-4", "row-5"])
        XCTAssertEqual(lab.connected, [1, 2, 4])
        try await lab.follow { lab.connected == [1, 2, 4, 5, 6, 7] }
        XCTAssertFalse(lab.attempts.contains { $0.generation == "row-3" })
        XCTAssertEqual(lab.keyed, [key(6)])
        // It gets its turn as soon as the list shows it running.
        lab.off = []
        lab.main.connect(1, listing: lab.listing)
        XCTAssertEqual(lab.wake?.at, lab.now)
        try await lab.step()
        XCTAssertEqual(lab.connected, Array(1...7))
        XCTAssertEqual(lab.reservations.count, 7)
        XCTAssertEqual(Set(lab.reservations), Set((2...8).map { key($0) }))
        XCTAssertEqual(lab.opened.count, 8)
        XCTAssertNil(lab.wake)
    }

    @MainActor
    func testFirstRouterUnreachableAssistantsWaitForAListThatShowsThemRunning() async throws {
        for state in [ComputerDirectory.State.off, .unknown] {
            let lab = FirstLab(roster([nil, nil], states: [state, state]))
            lab.start()
            XCTAssertEqual(lab.wake?.at, 102)
            lab.main.connect(1, listing: roster([nil, nil], states: [.unknown, .working]))
            try await lab.step()
            XCTAssertEqual(lab.attempts, [roster([nil, nil]).entries[2].identity])
            XCTAssertEqual(lab.redemptions, 1)
        }
    }

    /// Just created, an assistant is still starting when the first list
    /// comes. Its chat opens soon after it is ready.
    @MainActor
    func testAssistantThatIsStillStartingIsConnectedWithinSeconds() async throws {
        let lab = FirstLab(new: 1)
        lab.readyAt = 103
        lab.main.connect(1, listing: lab.listing)
        lab.start()
        try await lab.follow { lab.connected == [1] }
        XCTAssertEqual(lab.now, 104)
        XCTAssertEqual(lab.attempts.count, 1)
        XCTAssertNil(lab.wake)
    }

    @MainActor
    func testListMissingTwiceHoldsUpAChatForSecondsOnly() async throws {
        let lab = FirstLab(new: 1)
        lab.readyAt = 101
        lab.main.connect(1, listing: lab.listing)
        let answer = lab.refresh
        lab.refresh = { [unowned lab] peer in
            if lab.main.refreshes == 2 { lab.refresh = answer }
            peer.connect(1)
        }
        lab.start()
        try await lab.follow { lab.connected == [1] }
        XCTAssertEqual(lab.now, 108)
        // Three questions, and one for the list with the new key.
        XCTAssertEqual(lab.main.refreshes, 4)
        XCTAssertNil(lab.wake)
    }

    @MainActor
    func testQuestionsGetRarerUntilThereIsNews() async throws {
        let lab = FirstLab(roster([nil], states: [.unknown]))
        lab.start()
        func questions(_ count: Int) async throws -> [Int64] {
            let start = lab.now
            var times: [Int64] = []
            for _ in 0..<count {
                try await lab.step(try XCTUnwrap(lab.wake).at - lab.now)
                times.append(lab.now - start)
            }
            return times
        }
        var times = try await questions(11)
        XCTAssertEqual(times, [2, 4, 8, 16, 30, 60, 120, 240, 480, 780, 1080])
        XCTAssertEqual(lab.main.refreshes, 11)
        // The same list again is no news.
        lab.main.connect(1, listing: roster([nil], states: [.unknown]))
        times = try await questions(1)
        XCTAssertEqual(times, [300])
        lab.router.background()
        lab.router.foreground()
        times = try await questions(7)
        XCTAssertEqual(times, [2, 4, 8, 16, 30, 60, 120])
        let listing = roster([nil], revision: 2, states: [.unknown])
        lab.main.connect(1, listing: listing)
        times = try await questions(7)
        XCTAssertEqual(times, [2, 4, 8, 16, 30, 60, 120])
        // An assistant was created: the computer has a newer list.
        let create = try AssistantOperation(operationID: "create", computer: listing.computer,
            target: listing.entries[0].identity, revision: 2,
            action: .create(name: "Home", character: .ginger, choice: nil))
        lab.main.report.receipt = try AssistantOperationResult(for: create, code: .applied,
            resolved: AssistantIdentity(id: "home", generation: "new", key: nil), revision: 3)
        lab.main.onChange?()
        times = try await questions(3)
        XCTAssertEqual(times, [2, 4, 8])
        // Nothing is about to change for one that is off.
        let quiet = FirstLab(roster([2], states: [.off]))
        quiet.start()
        XCTAssertEqual(quiet.wake?.at, 130)
    }

    /// Deleted and created again under the same name: a new assistant with
    /// its own chat.
    @MainActor
    func testFirstRouterSameNameCreatedAgainGetsItsOwnChat() async throws {
        let lab = FirstLab()
        lab.pending = false
        lab.refresh = { peer in peer.connect(1, listing: roster([2], revision: 2)) }
        lab.start()
        try await lab.step()
        let first = lab.router.capture(key(2).hex)
        XCTAssertNotNil(first)
        lab.resolved = 3
        lab.refresh = { peer in peer.connect(1, listing: roster([3], revision: 4, generation: "again")) }
        lab.main.connect(1, listing: roster([nil], revision: 3, generation: "again"))
        try await lab.step()
        XCTAssertEqual(lab.reservations, [key(2), key(3)])
        XCTAssertNotNil(lab.router.capture(key(3).hex))
        XCTAssertEqual(lab.router.capture(key(2).hex), first)
        XCTAssertNil(lab.wake)
    }

    /// The answer to a change the user made earlier is saved on the phone.
    /// It must not keep new assistants out.
    @MainActor
    func testFirstRouterRefusedEarlierChangeDoesNotBlockNewAssistants() async throws {
        let lab = FirstLab(new: 2)
        let rename = try AssistantOperation(operationID: "rename", computer: key(1), target: lab.listing.entries[0].identity,
                                            revision: 1, action: .edit(name: "Other", character: nil))
        let refused = try AssistantOperationResult(for: rename, code: .stale)
        lab.refresh = { [unowned lab] peer in
            peer.connect(1, listing: lab.listing)
            peer.report.receipt = refused
            peer.onChange?()
        }
        lab.refresh?(lab.main)
        lab.start()
        try await lab.follow { lab.connected == [1, 2] }
        XCTAssertEqual(lab.now, 100)
    }

    @MainActor
    func testFirstRouterExtraOnlyOfflineUnknownOrInvalidOwnerCannotIssue() {
        let lab = FirstLab()
        lab.main.connect(2, listing: roster())
        lab.start()
        XCTAssertNil(lab.wake)
        lab.main.connect(1, listing: roster(), epoch: 0)
        XCTAssertNil(lab.wake)
        lab.main.connect(1, listing: roster())
        for state in [AssistantState.offline(since: .distantPast), .connecting, .unknown] {
            lab.main.assistants[0].state = state
            lab.main.onChange?()
            XCTAssertNotEqual(lab.wake?.at, lab.now)
        }
        lab.main.assistants[0].state = .idle
        // Its list is on the way.
        lab.main.report.directory = nil
        lab.main.report.refreshing = true
        lab.main.onChange?()
        XCTAssertNil(lab.wake)
        lab.main.report.directory = roster()
        lab.main.report.refreshing = false
        lab.main.scope?.wipe = 1
        lab.main.onChange?()
        XCTAssertNil(lab.wake)
        XCTAssertTrue(lab.attempts.isEmpty)
    }

    /// The list is there. The answer about the AI choices is on its way,
    /// comes in the middle, or never.
    @MainActor
    func testFirstRouterConnectsWhileTheAIChoicesAreAskedFor() async throws {
        for answered in [false, true] {
            let lab = FirstLab()
            lab.pending = false
            lab.main.report.refreshing = true
            if answered {
                lab.duringDrain = { [unowned lab] _ in
                    lab.main.report.refreshing = false
                    lab.main.onChange?()
                }
            }
            lab.start()
            XCTAssertEqual(lab.wake?.at, lab.now)
            try await lab.step()
            XCTAssertEqual(lab.redemptions, 1)
            XCTAssertNotNil(lab.router.capture(key(2).hex))
        }
    }

    @MainActor
    func testFirstRouterSyntheticMissingHalfBacksOffAndRotatesAcrossRowsAndMains() async throws {
        for receipt in [false, true] {
            let lab = FirstLab(roster([nil, 3]))
            lab.receipt = receipt
            lab.grant = !receipt
            lab.install(key(11)).connect(11, listing: roster([12], main: 11), device: 211)
            lab.start()
            try await lab.step()
            XCTAssertTrue(lab.reservations.isEmpty)
            try await lab.step()
            try await lab.step()
            XCTAssertEqual(lab.keyed, [key(12), key(3)])
            for delay: Int64 in [5, 10, 20, 40, 80, 160, 300, 300] {
                for _ in 0..<4 { lab.main.onChange?() }
                try await lab.step(delay)
            }
            XCTAssertEqual(lab.reservations, [key(12), key(3)])
            XCTAssertEqual(lab.intents.count, 9)
            XCTAssertEqual(Set(lab.intents.map(ObjectIdentifier.init)).count, 9)
            XCTAssertTrue(lab.intents.allSatisfy(\.cancelled))
        }
    }

    @MainActor
    func testFirstRouterSyntheticWrongGenerationRevisionAndSiblingKeyRefused() async throws {
        for mode in 0..<3 {
            let lab = FirstLab(roster([nil, 3]))
            let directory = roster([2], generation: mode == 0 ? "replacement" : "row")
            let target = directory.entries[1].identity
            let operation = try AssistantOperation(operationID: "different", computer: key(1), target: target,
                                                    revision: 1, action: .enroll(device: key(201)))
            if mode == 2 { lab.resolved = 3 }
            else {
                lab.substitute = try AssistantOperationResult(for: operation, code: .applied, revision: mode == 0 ? 1 : 2)
            }
            lab.start()
            try await lab.step()
            XCTAssertTrue(lab.reservations.isEmpty)
            XCTAssertEqual(lab.redemptions, 0)
            XCTAssertEqual(lab.main.refreshes, 0)
        }
    }

    @MainActor
    func testFirstRouterRevocationOrRefreshBeforeResolutionCannotBeUndone() async throws {
        for refresh in [true, false] {
            let lab = FirstLab()
            lab.beforeResolve = { [unowned lab] in
                let access = lab.main.report.access!
                if refresh {
                    _ = await lab.router.assistantIntent(.refresh, using: access)
                } else {
                    lab.router.forget(assistantID: key(1).hex, pairing: access.owner.scope.device)
                    lab.main.connect(1, listing: roster())
                }
                XCTAssertTrue(lab.intents[0].cancelled)
            }
            lab.start()
            try await lab.step()
            XCTAssertTrue(lab.reservations.isEmpty)
            if !refresh { XCTAssertNil(lab.wake) }
        }
    }

    @MainActor
    func testFirstRouterForeignClaimIncludingTransientClaimStopsResolution() async throws {
        for transient in [false, true] {
            let lab = FirstLab()
            let other = lab.install(key(11))
            other.connect(11, listing: roster(transient ? [] : [2], main: 11), device: 211)
            lab.duringDrain = { [unowned lab] _ in
                other.connect(11, listing: roster([2], main: 11, revision: 2), device: 211)
                other.connect(11, listing: roster([], main: 11, revision: 3), device: 211)
                XCTAssertTrue(lab.intents[0].cancelled)
            }
            lab.start()
            try await lab.step()
            XCTAssertEqual(lab.reservations.count, transient ? 1 : 0)
            XCTAssertEqual(lab.redemptions, 0)
        }
    }

    @MainActor
    func testFirstRouterArchivedOccupiedOrWrongSlotNeverReceivesTransfer() async throws {
        for mode in 0..<4 {
            let lab = FirstLab()
            let extra = lab.install(key(2), as: mode == 2 ? .additional(key(3)) : nil)
            if mode < 2 {
                extra.connect(2, device: 202)
                if mode == 0 { extra.forget(assistantID: key(2).hex, pairing: key(202).hex) }
            }
            if mode == 3 { extra.blocked = true }
            lab.start()
            let old = lab.router.capture(key(2).hex)
            try await lab.step()
            XCTAssertEqual(lab.router.capture(key(2).hex), old)
            if mode == 0 { XCTAssertTrue(lab.router.assistants.contains { $0.id == key(2).hex && $0.state.isDisconnected }) }
            XCTAssertTrue(lab.reservations.isEmpty)
            XCTAssertEqual(lab.selections, 0)
            XCTAssertTrue(extra.withdrawals.isEmpty)
        }
    }

    @MainActor
    func testFirstRouterLegacyOrUnreadableAssociationNeverReserves() async throws {
        for fails in [false, true] {
            let lab = FirstLab()
            lab.association = { _ in
                if fails { throw LinkSlotFactory.Failure.unavailable }
                return .legacy
            }
            lab.start()
            try await lab.step()
            XCTAssertTrue(lab.reservations.isEmpty)
            XCTAssertEqual(lab.wake?.at, 105)
        }
    }

    @MainActor
    func testFirstRouterReentrantAssociationReplacesGenerationBeforeReservation() async throws {
        let lab = FirstLab()
        lab.association = { [unowned lab] _ in
            lab.main.connect(1, listing: roster(revision: 2, generation: "next"))
            XCTAssertTrue(lab.intents[0].cancelled)
            return nil
        }
        lab.start()
        try await lab.step()
        XCTAssertTrue(lab.reservations.isEmpty)
        XCTAssertEqual(lab.redemptions, 0)
    }

    @MainActor
    func testFirstRouterForgetDuringReservationLeavesOnlyRecoverableEmptySlot() async throws {
        let lab = FirstLab()
        lab.onReserve = { [unowned lab] in
            lab.router.forget(assistantID: key(1).hex, pairing: key(200).hex)
        }
        lab.start()
        try await lab.step()
        XCTAssertEqual(lab.opened, [.legacy])
        XCTAssertFalse(lab.router.stateKnown)
        try await lab.step()
        XCTAssertTrue(lab.router.stateKnown)
        XCTAssertEqual(lab.opened, [.legacy, .additional(key(2))])
        XCTAssertEqual(lab.selections, 0)
        XCTAssertNil(lab.wake)
    }

    @MainActor
    func testFirstRouterDrainRechecksOrderAssociationAndVacancy() async throws {
        for mode in 0..<4 {
            let lab = FirstLab()
            lab.duringDrain = { [unowned lab] extra in
                switch mode {
                case 0: lab.catalog.reverse()
                case 1: lab.association = { _ in .legacy }
                case 2: extra.blocked = true
                default: extra.wait(204)
                }
            }
            lab.start()
            try await lab.step()
            XCTAssertEqual(lab.selections, 1)
            XCTAssertEqual(lab.redemptions, 0)
            XCTAssertEqual(lab.main.refreshes, 0)
            let extra = try XCTUnwrap(lab.peers[key(2)])
            XCTAssertTrue(extra.withdrawals.isEmpty)
            if mode == 3 {
                XCTAssertEqual(extra.pendingEnrollmentDevice, key(204).hex)
                XCTAssertNotNil(lab.router.pairing)
            }
        }
    }

    @MainActor
    func testFirstRouterSuspensionAndTransientOwnerLossDuringDrainLatchCancellation() async throws {
        for mode in 0..<3 {
            let lab = FirstLab()
            lab.duringDrain = { [unowned lab] _ in
                let original = lab.main.report
                switch mode {
                case 0: lab.router.background(); lab.router.foreground()
                case 1: lab.main.report.directory = nil
                default: lab.main.connect(1, listing: roster(), device: 203)
                }
                lab.main.onChange?()
                lab.main.report = original
                lab.main.onChange?()
                XCTAssertTrue(lab.intents[0].cancelled)
            }
            lab.start()
            try await lab.step()
            XCTAssertEqual(lab.redemptions, 0)
            XCTAssertEqual(lab.main.refreshes, 0)
        }
    }

    @MainActor
    func testFirstRouterClearedDirectoryRequiresExactReceiptAndCurrentAccess() async throws {
        for mode in 0..<3 {
            let lab = FirstLab()
            lab.afterPin = { [unowned lab] _ in
                switch mode {
                case 0: lab.main.report.enrollmentResult = nil
                case 1: lab.main.report.enrolling = lab.attempts[0]
                default: lab.main.connect(1)
                }
                lab.main.onChange?()
                XCTAssertTrue(lab.intents[0].cancelled)
            }
            lab.start()
            try await lab.step()
            XCTAssertEqual(lab.main.refreshes, 0)
            XCTAssertNil(lab.router.capture(key(2).hex))
        }
    }

    @MainActor
    func testFirstRouterPendingExpiryAndRemovalWithdrawOnlyOriginalDevice() async throws {
        for mode in 0..<3 {
            let lab = FirstLab()
            lab.start()
            try await lab.step()
            let peer = try XCTUnwrap(lab.peers[key(2)])
            XCTAssertEqual(lab.wake?.at, 160)
            var outcome = await lab.router.removals.start(key(11), erase: false, in: lab.router)
            XCTAssertEqual(outcome, .refused)
            XCTAssertTrue(peer.withdrawals.isEmpty)
            if mode == 0 { try await lab.step(60) }
            else {
                if mode == 2 { peer.wait(203) }
                outcome = await lab.router.removals.start(key(1), erase: false, in: lab.router)
                XCTAssertEqual(outcome, .removed)
            }
            if mode == 2 {
                XCTAssertTrue(peer.withdrawals.isEmpty)
                XCTAssertEqual(peer.pendingEnrollmentDevice, key(203).hex)
            } else {
                XCTAssertEqual(peer.withdrawals, [key(201).hex])
                XCTAssertNil(peer.pendingEnrollmentDevice)
            }
        }
    }

    @MainActor
    func testFirstRouterSecondResolutionFailurePreservesEarlierPendingDevice() async throws {
        let lab = FirstLab()
        lab.refresh = { peer in peer.connect(1, listing: roster([2, nil], revision: 2)) }
        lab.start()
        try await lab.step()
        let first = try XCTUnwrap(lab.peers[key(2)])
        lab.resolved = 3
        lab.duringDrain = { [unowned lab] _ in
            lab.main.report.enrollmentResult = nil
            lab.main.onChange?()
            XCTAssertTrue(lab.intents.last?.cancelled == true)
        }
        try await lab.step()
        XCTAssertEqual(lab.attempts.count, 2)
        XCTAssertEqual(lab.redemptions, 1)
        XCTAssertEqual(first.pendingEnrollmentDevice, key(201).hex)
        XCTAssertTrue(first.withdrawals.isEmpty)
        XCTAssertNil(lab.router.pairing)
    }

    @MainActor
    func testFirstRouterStaleAndOfflineDoNotRetirePendingDevice() async throws {
        let lab = FirstLab(roster(revision: 3))
        lab.start()
        try await lab.step()
        let peer = try XCTUnwrap(lab.peers[key(2)])
        lab.main.connect(1, listing: roster([], revision: 2))
        lab.main.enrollmentLive = false
        lab.main.onChange?()
        XCTAssertTrue(peer.withdrawals.isEmpty)
        lab.main.connect(1, listing: roster([2], revision: 4, states: [.unknown]))
        XCTAssertTrue(peer.withdrawals.isEmpty)
        lab.main.connect(1, listing: roster([4], revision: 5, generation: "replacement"))
        XCTAssertEqual(peer.withdrawals, [key(201).hex])
    }
}
