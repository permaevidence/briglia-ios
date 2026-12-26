import BrigliaLink
import XCTest

private func publicKey(_ n: Int) -> LinkPublicKey {
    try! LinkSecretKey(bytes: Array(repeating: 0, count: 31) + [UInt8(n)]).publicKey
}

private func directory(_ main: Int, _ extras: [Int?], revision: Int64 = 1,
                       states: [ComputerDirectory.State] = [], generation: String = "g") -> ComputerDirectory {
    let entries = ([Optional(main)] + extras).enumerated().map { index, key in
        let identity = try! AssistantIdentity(id: index == 0 ? "default" : "assistant-\(index)",
                                              generation: index == 0 ? "main" : "\(generation)-\(index)",
                                              key: key.map(publicKey))
        return try! ComputerDirectory.Entry(identity: identity, character: AssistantCharacter.allCases[index],
            name: "Name \(index)", state: index > 0 && index <= states.count ? states[index - 1] : .free)
    }
    return try! ComputerDirectory(computer: publicKey(main), revision: revision, name: "Same",
                                  reason: entries.count == 8 ? .full : nil, entries: entries)
}

/// No real tasks, time, persistence, host, relay or UI. Each step runs
/// precisely one scheduled turn, including any reentrant link reports.
@MainActor
private final class EnrollmentLab {
    typealias Fire = @MainActor () async -> Void
    var now: Int64 = 100
    var wake: (id: Int, at: Int64, fire: Fire)?
    var scheduled = 0
    var catalog: [LinkSlot] = [.legacy]
    var readable = true
    var blocked: Set<LinkPublicKey> = []
    /// Their places can't be opened.
    var broken: Set<LinkPublicKey> = []
    /// These answer "not now" to a removal.
    var refusing: Set<LinkPublicKey> = []
    let removals = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var reserved: [LinkPublicKey] = []
    var requests: [AssistantIdentity] = []
    var intents: [EnrollmentIntent] = []
    var consents = 0
    var allowScan = false
    var starting = false
    var afterAssociation: (() -> Void)?
    var duringTransfer: (@MainActor (EnrollmentLink, EnrollmentIntent) async -> Bool)?
    let main = EnrollmentLink()
    var others: [LinkPublicKey: EnrollmentLink] = [:]

    init() { main.lab = self }
    deinit { try? FileManager.default.removeItem(at: removals) }

    @discardableResult
    func install(_ key: LinkPublicKey) -> EnrollmentLink {
        let link = EnrollmentLink()
        link.lab = self
        others[key] = link
        catalog.append(.additional(key))
        return link
    }

    lazy var router = AssistantLinkRouter(factory: .init(slots: { [unowned self] in
        guard readable else { throw LinkSlotFactory.Failure.invalidCatalog }
        return catalog
    }, open: { [unowned self] slot in
        if let key = slot.assistant {
            if broken.contains(key) { throw LinkSlotFactory.Failure.unavailable }
            return .init(link: try XCTUnwrap(others[key]))
        }
        return .init(link: main)
    }, association: { [unowned self] key in
        afterAssociation?()
        if blocked.contains(key) { throw LinkSlotFactory.Failure.unavailable }
        return others[key] == nil ? nil : .additional(key)
    }, reserve: { [unowned self] key in
        XCTAssertNil(others[key])
        reserved.append(key)
        install(key).stateKnown = !starting
        return .additional(key)
    }, removals: removals), now: { [unowned self] in now }, consent: { [unowned self] _ in
        consents += 1
        return allowScan
    }, schedule: { $0() })

    func start() {
        router.observeEnrollment { [unowned self] delay, fire in
            XCTAssertNil(wake)
            scheduled += 1
            let id = scheduled
            wake = (id, now + delay, fire)
            return { [weak self] in if self?.wake?.id == id { self?.wake = nil } }
        }
    }

    func step(_ advance: Int64 = 0, file: StaticString = #filePath, line: UInt = #line) async {
        now += advance
        guard let turn = wake, turn.at <= now else {
            XCTFail("No turn due", file: file, line: line)
            return
        }
        wake = nil
        await turn.fire()
    }

    var keys: [LinkPublicKey] { requests.compactMap(\.key) }
}

private final class EnrollmentLink: EnrollmentPeer, ComputerRemovalEndpoint {
    weak var lab: EnrollmentLab?
    var onChange: (() -> Void)?
    var stateKnown = true
    var assistants: [Assistant] = []
    var scope: ChatScope?
    var report: AssistantDesk.Report?
    var view = RemoteView()
    var enrollmentLive = true
    var enrollmentVacant: Bool { stateKnown && assistants.allSatisfy(\.state.isDisconnected) && pairing == nil }
    /// As the store of a computer's first assistant keeps it, by pairing.
    var noted: [String: Set<String>] = [:]
    var connectedAssistants: Set<String>? { scope.map { noted[$0.device] ?? [] } }
    func noteConnected(_ assistant: AssistantIdentity, computer: LinkPublicKey, device: String) {
        XCTAssertEqual(scope?.device, device)
        XCTAssertEqual(scope?.assistant, computer.hex)
        if let key = assistant.key { noted[device, default: []].insert(key.hex) }
    }
    private var pendingDevice: String?
    @MainActor var pendingEnrollmentDevice: String? { pendingDevice }
    var pairing: PairingWait?
    var pairingRemoved: String?
    var notice: String?
    var refreshes = 0
    var scans = 0
    var withdrawals = 0
    var sent = 0
    var commandTag: UUID?

    func connect(_ key: LinkPublicKey, directory: ComputerDirectory? = nil, device: Int = 200, journal: AssistantJournal? = nil) {
        pairing = nil
        pendingDevice = nil
        assistants = [Assistant(id: key.hex, name: "Same", computer: "Same", version: "", state: .idle,
                                unread: 0, preview: "", accent: .sage)]
        let owner = ChatScope(assistant: key.hex, device: publicKey(device).hex, wipe: 0)
        scope = owner
        var desk = AssistantDesk()
        desk.restore(journal ?? AssistantJournal(owner: .init(scope: owner, pairing: 1)))
        desk.refresh()
        report = desk.report
        report?.refreshing = false
        report?.directory = directory
        onChange?()
    }

    /// What it once said itself, saved with its pairing.
    func belongs(to directory: ComputerDirectory?, as identity: AssistantIdentity) {
        report?.computer = directory?.computer
        report?.identity = identity
        onChange?()
    }

    func wait(until: Int64) {
        pairing = PairingWait(name: "Same", expires: Date(timeIntervalSince1970: Double(until)))
        pendingDevice = publicKey(201).hex
        onChange?()
    }

    @MainActor
    func transfer(_ target: AssistantIdentity, using access: AssistantDesk.Access,
                  to destination: EnrollmentPeer, intent: EnrollmentIntent) async -> Bool {
        guard let lab, let extra = destination as? EnrollmentLink, let key = target.key else { return false }
        XCTAssertEqual(report?.access, access)
        XCTAssertFalse(intent.cancelled)
        lab.requests.append(target)
        lab.intents.append(intent)
        report?.enrolling = target
        onChange?()
        defer { report?.enrolling = nil; onChange?() }
        if let handler = lab.duringTransfer { return await handler(extra, intent) }
        extra.connect(key, device: 220 + lab.requests.count)
        extra.belongs(to: report?.directory, as: target)
        return true
    }

    @MainActor
    func remove(assistant: String, pairing: String, erase: Bool) async -> Bool {
        if let lab, lab.refusing.contains(where: { $0.hex == assistant }) { return false }
        guard scope?.assistant == assistant, scope?.device == pairing else { return true }
        ends.append(erase ? "erased" : "ended")
        report = nil
        scope = nil
        if erase { assistants = [] } else { assistants[0].state = .disconnected }
        onChange?()
        return true
    }

    /// Whether the draft could be stored, and what became of the pairing.
    var draftKept = true
    var ends: [String] = []
    @MainActor func keepDraft() async -> Bool {
        ends.append("draft")
        return draftKept
    }

    func withdrawEnrollment(device: String) {
        XCTAssertEqual(device, pendingEnrollmentDevice)
        withdrawals += 1
        pairing = nil
        pendingDevice = nil
        onChange?()
    }

    func assistantOperations(for id: String) -> AssistantDesk.Report? { report }
    @MainActor func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access) async -> Bool {
        guard case .refresh = intent else { XCTFail("Unexpected request"); return false }
        refreshes += 1
        onChange?()
        return true
    }

    func pairingID(for id: String) -> String? { scope?.assistant == id ? scope?.device : nil }
    func chatID(for id: String) -> String? { scope?.assistant == id ? scope.map(ChatFront.identity) : nil }
    func composerGeneration(for id: String) -> Int { 0 }
    func forget(assistantID: String, pairing: String?) {
        scope = nil
        assistants[0].state = .disconnected
        onChange?()
    }
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) {
        scans += 1
        wait(until: 200)
        completion(nil)
    }
    func cancelPairing() { pairing = nil; pendingDevice = nil; onChange?() }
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
    func send(_ draft: Draft, to id: String) { sent += 1 }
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
    func remote(for id: String) -> RemoteView? { view }
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? { commandTag }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? { nil }
    func refreshRemote(assistantID: String) {}
    func hostPicker(open: Bool, assistantID: String) {}
    func hostRetry(assistantID: String) {}
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? { commandTag }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { nil }
}

final class AutomaticEnrollmentTests: XCTestCase {
    @MainActor
    func testUpgradeActivationOnceThenCreateWithoutConsentOrChangingChat() async throws {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [2]))
        let original = try XCTUnwrap(lab.router.capture(publicKey(1).hex))
        lab.router.foreground()
        XCTAssertNil(lab.wake)
        lab.start()
        lab.start()
        var nested = false
        lab.router.onChange = { [weak lab] in
            if !nested { nested = true; lab?.main.onChange?() }
        }
        for _ in 0..<20 { lab.main.onChange?() }
        XCTAssertEqual(lab.scheduled, 1)
        await lab.step()
        XCTAssertTrue(nested)
        XCTAssertNil(lab.wake)
        XCTAssertNotNil(lab.router.capture(publicKey(2).hex))
        lab.main.connect(publicKey(1), directory: directory(1, [2, 3], revision: 2))
        await lab.step()
        XCTAssertEqual(lab.keys, [publicKey(2), publicKey(3)])
        XCTAssertEqual(lab.router.capture(publicKey(1).hex), original)
        XCTAssertEqual(lab.consents, 0)
        XCTAssertEqual(lab.main.scans, 0)
        XCTAssertNil(lab.wake)
    }

    @MainActor
    func testSameNamesTwoComputersRoundRobinAndUnresolvedRows() async {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [nil, 2, 3, 4, 5, 6, 7], states: [.unknown, .off]))
        lab.install(publicKey(11)).connect(publicKey(11), directory: directory(11, [12, 13, 14, 15, 16, 17, 18]))
        lab.start()
        for _ in 0..<12 { await lab.step() }
        XCTAssertEqual(lab.keys, [3, 12, 4, 13, 5, 14, 6, 15, 7, 16, 17, 18].map(publicKey))
        XCTAssertEqual(lab.wake?.at, 102)
        await lab.step(2)
        XCTAssertEqual(lab.main.refreshes, 1)
        XCTAssertEqual(lab.wake?.at, 104)
        lab.main.connect(publicKey(1), directory: directory(1, [8, 2, 3, 4, 5, 6, 7], revision: 2))
        await lab.step()
        await lab.step()
        XCTAssertEqual(Set(lab.keys.suffix(2)), [publicKey(8), publicKey(2)])
        XCTAssertEqual(lab.router.assistants.count, 16)
        XCTAssertNil(lab.wake)
    }

    @MainActor
    func testHandoffIsNotAConnectionAndPendingTransportIsLeftAlone() async throws {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [2, 3]))
        lab.duringTransfer = { extra, _ in extra.wait(until: 320); return true }
        lab.start()
        await lab.step()
        let child = try XCTUnwrap(lab.others[publicKey(2)])
        XCTAssertNil(lab.router.capture(publicKey(2).hex))
        XCTAssertNil(lab.router.pairing)
        XCTAssertNotNil(child.pairing)
        lab.duringTransfer = nil
        await lab.step()
        lab.now += 100
        lab.router.background()
        XCTAssertNil(lab.wake)
        lab.router.foreground()
        XCTAssertEqual(lab.wake?.at, 320)
        XCTAssertEqual(child.withdrawals, 0)
        XCTAssertEqual(lab.keys, [publicKey(2), publicKey(3)])
        child.connect(publicKey(2))
        let original = try XCTUnwrap(lab.router.capture(publicKey(2).hex))
        lab.main.enrollmentLive = false
        lab.main.report = nil
        lab.main.onChange?()
        lab.router.send(Draft(text: "Here"), to: publicKey(2).hex)
        XCTAssertEqual(child.sent, 1)
        XCTAssertEqual(lab.router.capture(publicKey(2).hex), original)
        XCTAssertNil(lab.wake)
    }

    @MainActor
    func testExpiryWithdrawsOnlyThePendingDeviceThenRequiresFreshAuthorization() async throws {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [2]))
        lab.duringTransfer = { extra, _ in extra.wait(until: 140); return true }
        lab.start()
        await lab.step()
        let extra = try XCTUnwrap(lab.others[publicKey(2)])
        XCTAssertEqual(lab.wake?.at, 140)
        lab.duringTransfer = nil
        await lab.step(40)
        XCTAssertEqual(extra.withdrawals, 1)
        XCTAssertNil(lab.router.capture(publicKey(2).hex))
        await lab.step(10)
        XCTAssertEqual(lab.keys, [publicKey(2), publicKey(2)])
        XCTAssertFalse(lab.intents[0] === lab.intents[1])
        XCTAssertEqual(lab.reserved, [publicKey(2)])
        XCTAssertNotNil(lab.router.capture(publicKey(2).hex))
    }

    @MainActor
    func testFailedAndLostResponsesBackOffWithOnlyOneWakeAndNoReplay() async {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [2]))
        lab.duringTransfer = { _, _ in false }
        lab.start()
        await lab.step()
        for interval: Int64 in [5, 10, 20, 40, 80, 160, 300, 300] {
            for _ in 0..<5 { lab.main.onChange?() }
            XCTAssertEqual(lab.wake?.at, lab.now + interval)
            await lab.step(interval)
        }
        lab.duringTransfer = { _, _ in true } // transport report never arrived
        await lab.step(300)
        XCTAssertEqual(lab.wake?.at, lab.now + 15)
        lab.duringTransfer = nil
        await lab.step(15)
        await lab.step(300)
        XCTAssertEqual(lab.intents.count, 11)
        XCTAssertEqual(Set(lab.intents.map(ObjectIdentifier.init)).count, 11)
        XCTAssertTrue(lab.intents.allSatisfy(\.cancelled))
        XCTAssertEqual(lab.reserved, [publicKey(2)])
        XCTAssertNil(lab.wake)
    }

    @MainActor
    func testStaleReceiptWaitsForAnotherReadingInsteadOfResubmitting() async throws {
        let lab = EnrollmentLab()
        let listing = directory(1, [2])
        lab.main.connect(publicKey(1), directory: listing)
        let operation = try AssistantOperation(operationID: "previous", computer: publicKey(1),
            target: listing.entries[1].identity, revision: 1, action: .enroll(device: publicKey(203)))
        lab.main.report?.enrollmentResult = try AssistantOperationResult(for: operation, code: .stale)
        lab.start()
        XCTAssertEqual(lab.wake?.at, 102)
        await lab.step(2)
        XCTAssertEqual(lab.main.refreshes, 1)
        XCTAssertTrue(lab.reserved.isEmpty)
        lab.main.connect(publicKey(1), directory: directory(1, [3], revision: 2, generation: "replacement"))
        await lab.step()
        XCTAssertEqual(lab.keys, [publicKey(3)])
    }

    @MainActor
    func testUnknownCatalogDelayedFirstReportRecoveryAndBlockedSlot() async throws {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [2, 3]))
        lab.readable = false
        lab.start()
        await lab.step()
        XCTAssertTrue(lab.reserved.isEmpty)
        XCTAssertEqual(lab.wake?.at, 105)
        lab.readable = true
        lab.blocked.insert(publicKey(2))
        lab.starting = true
        await lab.step(5)
        await lab.step()
        await lab.step()
        XCTAssertEqual(lab.reserved, [publicKey(3)])
        XCTAssertTrue(lab.requests.isEmpty)
        let extra = try XCTUnwrap(lab.others[publicKey(3)])
        extra.stateKnown = true
        extra.onChange?()
        lab.starting = false
        lab.blocked = []
        await lab.step(5)
        await lab.step()
        XCTAssertEqual(Set(lab.keys), [publicKey(2), publicKey(3)])
        lab.catalog.removeLast()
        lab.router.recover()
        XCTAssertFalse(lab.router.stateKnown)
        XCTAssertNotNil(lab.router.capture(publicKey(3).hex))
        XCTAssertEqual(lab.reserved.count, 2)
    }

    @MainActor
    func testNoLegacyAuthorityNoArchiveMigrationAndNoOfflineFallback() async throws {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(2))
        let archive = lab.install(publicKey(3))
        archive.connect(publicKey(3))
        archive.forget(assistantID: publicKey(3).hex, pairing: archive.scope?.device)
        lab.start()
        let legacy = try XCTUnwrap(lab.router.capture(publicKey(2).hex))
        XCTAssertNil(lab.wake)
        lab.main.report?.directory = directory(1, [2, 3, 4])
        lab.main.onChange?()
        XCTAssertNil(lab.wake)
        lab.main.report = nil
        let owner = lab.install(publicKey(1))
        owner.connect(publicKey(1), directory: directory(1, [2, 3, 4]))
        owner.enrollmentLive = false
        // Forgotten by itself, under the pairing its computer still has.
        owner.noted = [publicKey(200).hex: [publicKey(3).hex]]
        lab.router.recover()
        XCTAssertNil(lab.wake)
        owner.enrollmentLive = true
        owner.onChange?()
        await lab.step()
        XCTAssertEqual(lab.keys, [publicKey(4)])
        XCTAssertEqual(lab.router.capture(publicKey(2).hex), legacy)
        XCTAssertNil(lab.router.capture(publicKey(3).hex))
        XCTAssertNil(lab.wake)
    }

    @MainActor
    func testAmbiguousKeyAndPendingDeletionFailClosed() async throws {
        let lab = EnrollmentLab()
        let listing = directory(1, [2])
        lab.main.connect(publicKey(1), directory: listing)
        let other = lab.install(publicKey(11))
        other.connect(publicKey(11), directory: directory(11, [2]))
        lab.start()
        XCTAssertNil(lab.wake)
        lab.main.report?.pending = try AssistantOperation(operationID: "delete", computer: publicKey(1),
            target: listing.entries[1].identity, revision: 1, action: .delete(confirmedName: "Name 1"))
        other.report = nil
        other.onChange?()
        XCTAssertNil(lab.wake)
        lab.main.report?.pending = nil
        lab.main.scope?.wipe = 1
        lab.main.onChange?()
        XCTAssertNil(lab.wake)
        XCTAssertTrue(lab.reserved.isEmpty)
    }

    @MainActor
    func testReentrantChangeBeforeReservationAndStaleGenerationDuringTransfer() async {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [2]))
        lab.afterAssociation = { [unowned lab] in
            lab.main.connect(publicKey(1), directory: directory(1, [3], revision: 2, generation: "next"))
        }
        lab.start()
        await lab.step()
        XCTAssertTrue(lab.reserved.isEmpty)
        lab.afterAssociation = nil
        lab.duringTransfer = { [unowned lab] _, intent in
            lab.main.connect(publicKey(1), directory: directory(1, [4], revision: 3, generation: "last"))
            XCTAssertTrue(intent.cancelled)
            return true
        }
        await lab.step()
        lab.duringTransfer = nil
        await lab.step()
        XCTAssertEqual(lab.keys, [publicKey(3), publicKey(4)])
        XCTAssertNil(lab.router.capture(publicKey(3).hex))
        lab.main.connect(publicKey(1), directory: directory(1, [3], revision: 2, generation: "next"))
        XCTAssertNil(lab.router.capture(publicKey(3).hex))
        XCTAssertEqual(lab.requests.count, 2)
    }

    @MainActor
    func testBackgroundCancelsAuthorizationAndConcurrentRequestCannotEnter() async throws {
        let lab = EnrollmentLab()
        let listing = directory(1, [2, 3])
        lab.main.connect(publicKey(1), directory: listing)
        let access = try XCTUnwrap(lab.main.report?.access)
        lab.duringTransfer = { [unowned lab] _, intent in
            let admitted = await lab.router.enrollAssistant(listing.entries[2].identity, using: access)
            XCTAssertFalse(admitted)
            lab.router.background()
            XCTAssertTrue(intent.cancelled)
            return false
        }
        lab.start()
        await lab.step()
        XCTAssertEqual(lab.reserved, [publicKey(2)])
        XCTAssertNil(lab.wake)
        lab.duringTransfer = nil
        lab.router.foreground()
        await lab.step()
        await lab.step(5)
        XCTAssertEqual(lab.keys, [publicKey(2), publicKey(3), publicKey(2)])
    }

    @MainActor
    func testManualScanKeepsConsentAndExcludesAutomaticWorkUntilSettled() async throws {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [2]))
        lab.start()
        let code = try PairingOffer(assistant: publicKey(11), relays: ["wss://relay.example"],
                                    secret: Array(repeating: 1, count: 16), name: "Same", expiresAt: 200).payload()
        lab.router.pair(code: code) { XCTAssertEqual($0, .withdrawn) }
        XCTAssertTrue(lab.reserved.isEmpty)
        lab.allowScan = true
        lab.router.pair(code: code) { XCTAssertNil($0) }
        let scanned = try XCTUnwrap(lab.others[publicKey(11)])
        XCTAssertEqual(lab.consents, 2)
        XCTAssertEqual(scanned.scans, 1)
        XCTAssertNotNil(lab.router.pairing)
        XCTAssertNil(lab.wake)
        scanned.connect(publicKey(11), directory: directory(11, [12]))
        await lab.step()
        await lab.step()
        XCTAssertEqual(lab.keys, [publicKey(2), publicKey(12)])
        XCTAssertEqual(lab.consents, 2)
    }

    @MainActor
    func testManualScanDuringAuthorizationWaitsForCancellationAndRunsOnce() async throws {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [2]))
        let code = try PairingOffer(assistant: publicKey(11), relays: ["wss://relay.example"],
                                    secret: Array(repeating: 1, count: 16), name: "Same", expiresAt: 200).payload()
        lab.allowScan = true
        lab.duringTransfer = { [unowned lab] _, intent in
            lab.router.pair(code: code) { XCTAssertNil($0) }
            XCTAssertTrue(intent.cancelled)
            XCTAssertNil(lab.others[publicKey(11)])
            return false
        }
        lab.start()
        await lab.step()
        XCTAssertEqual(lab.others[publicKey(11)]?.scans, 1)
        XCTAssertNotNil(lab.router.pairing)
        XCTAssertNil(lab.wake)
        lab.router.cancelPairing()
        lab.duringTransfer = nil
        await lab.step(5)
        XCTAssertNotNil(lab.router.capture(publicKey(2).hex))
        XCTAssertEqual(lab.consents, 1)
    }

    @MainActor
    func testRevocationBeforeAndDuringAuthorizationDoesNotFallBack() async throws {
        let lab = EnrollmentLab()
        let listing = directory(1, [2])
        lab.main.connect(publicKey(1), directory: listing)
        let old = try XCTUnwrap(lab.main.report?.access)
        lab.start()
        let obsolete = try XCTUnwrap(lab.wake?.fire)
        lab.router.forget(assistantID: publicKey(1).hex, pairing: old.owner.scope.device)
        await obsolete()
        lab.main.connect(publicKey(1), directory: listing)
        XCTAssertNil(lab.wake)
        XCTAssertTrue(lab.reserved.isEmpty)
        lab.main.connect(publicKey(1), directory: listing, device: 202)
        let op = try AssistantOperation(operationID: "refused", computer: publicKey(1),
            target: listing.entries[1].identity, revision: 1, action: .enroll(device: publicKey(203)))
        let revoked = try AssistantOperationResult(for: op, code: .revoked)
        lab.duringTransfer = { [unowned lab] _, intent in
            lab.main.report?.enrollmentResult = revoked
            lab.main.onChange?()
            XCTAssertTrue(intent.cancelled)
            return false
        }
        await lab.step()
        lab.main.connect(publicKey(1), directory: listing, device: 202)
        lab.router.foreground()
        XCTAssertNil(lab.wake)
        let admitted = await lab.router.enrollAssistant(listing.entries[1].identity, using: old)
        XCTAssertFalse(admitted)
        XCTAssertEqual(lab.keys, [publicKey(2)])
        // It sends a newer list to this very phone: it wasn't removed.
        lab.duringTransfer = nil
        lab.main.connect(publicKey(1), directory: directory(1, [2], revision: 2), device: 202)
        await lab.step((lab.wake?.at ?? lab.now) - lab.now)
        XCTAssertNotNil(lab.router.capture(publicKey(2).hex))
    }

    @MainActor
    func testRemovalStopsOnlyItsComputerAndWithdrawsOnlyItsPendingTransport() async throws {
        let lab = EnrollmentLab()
        let listing = directory(1, [2, 3])
        lab.main.connect(publicKey(1), directory: listing)
        lab.install(publicKey(11)).connect(publicKey(11), directory: directory(11, [12]))
        lab.duringTransfer = { extra, _ in extra.wait(until: 300); return true }
        lab.start()
        await lab.step()
        let pending = try XCTUnwrap(lab.others[publicKey(2)])
        lab.refusing = [publicKey(1)]
        var outcome = await lab.router.removals.start(publicKey(1), erase: true, in: lab.router)
        XCTAssertEqual(outcome, .unfinished)
        XCTAssertEqual(pending.withdrawals, 1)
        lab.duringTransfer = nil
        await lab.step()
        XCTAssertEqual(lab.keys, [publicKey(2), publicKey(12)])
        XCTAssertNil(lab.wake)

        lab.refusing = []
        outcome = await lab.router.removals.start(publicKey(1), erase: true, in: lab.router)
        XCTAssertEqual(outcome, .removed)
        XCTAssertNil(lab.wake)
        XCTAssertNotNil(lab.router.capture(publicKey(12).hex))
        lab.main.connect(publicKey(1), directory: listing, device: 202)
        await lab.step()
        XCTAssertEqual(lab.keys.last, publicKey(3))
        await lab.step(10)
        XCTAssertEqual(lab.keys.last, publicKey(2))
        XCTAssertNil(lab.wake)
    }

    @MainActor
    func testRemovalWaitsForADelayedPairingReportAndNeverBecomesScannerState() async throws {
        let lab = EnrollmentLab()
        let listing = directory(1, [2, 3])
        lab.main.connect(publicKey(1), directory: listing)
        lab.duringTransfer = { _, _ in true }
        lab.start()
        await lab.step()
        let extra = try XCTUnwrap(lab.others[publicKey(2)])
        let outcome = await lab.router.removals.start(publicKey(1), erase: false, in: lab.router)
        XCTAssertEqual(outcome, .unfinished)
        XCTAssertTrue(lab.router.removals.isAtWork(on: publicKey(1).hex, lab.router))
        extra.wait(until: 200)
        XCTAssertEqual(extra.withdrawals, 1)
        for _ in 0..<1_000 where !lab.router.removals.entries.isEmpty { await Task.yield() }
        XCTAssertTrue(lab.router.removals.entries.isEmpty)

        lab.main.connect(publicKey(1), directory: listing, device: 202)
        await lab.step()
        let next = try XCTUnwrap(lab.others[publicKey(3)])
        next.pairingRemoved = "removed"
        next.onChange?()
        XCTAssertNil(lab.router.pairingRemoved)
        XCTAssertNil(lab.router.capture(publicKey(3).hex))
        XCTAssertEqual(lab.wake?.at, 110)
    }

    /// With "keep" and with "erase", without closing the app in between.
    @MainActor
    func testAllAssistantsComeBackAfterTheirComputerWasRemovedAndScannedAgain() async {
        for erase in [true, false] {
            let lab = EnrollmentLab()
            let listing = directory(1, [2, 3])
            lab.main.connect(publicKey(1), directory: listing)
            lab.start()
            await lab.step()
            await lab.step()
            let former = [2, 3].map { lab.router.capture(publicKey($0).hex) }
            XCTAssertFalse(former.contains(nil))
            let outcome = await lab.router.removals.start(publicKey(1), erase: erase, in: lab.router)
            XCTAssertEqual(outcome, .removed)
            XCTAssertEqual(lab.router.assistants.count, erase ? 0 : 3)
            XCTAssertTrue(lab.router.assistants.allSatisfy(\.state.isDisconnected))
            XCTAssertNil(lab.wake)

            lab.main.connect(publicKey(1), directory: listing, device: 202)
            await lab.step()
            await lab.step()
            XCTAssertEqual(lab.keys, [2, 3, 2, 3].map(publicKey))
            // Each one in its own place again, never in a second one.
            XCTAssertEqual(lab.reserved, [2, 3].map(publicKey))
            XCTAssertEqual(lab.router.assistants.count, 3)
            for (index, n) in [2, 3].enumerated() {
                let now = lab.router.capture(publicKey(n).hex)
                XCTAssertNotNil(now)
                XCTAssertNotEqual(now, former[index])
            }
            XCTAssertNil(lab.wake)
        }
    }

    @MainActor
    func testForgottenAssistantWaitsForANewScanAndARecreatedOneGetsItsOwnChat() async throws {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [2, 3]))
        lab.start()
        await lab.step()
        await lab.step()
        lab.router.forget(assistantID: publicKey(2).hex, pairing: lab.router.pairingID(for: publicKey(2).hex))
        lab.main.onChange?()
        XCTAssertNil(lab.router.capture(publicKey(2).hex))
        XCTAssertNil(lab.wake)

        let outcome = await lab.router.removals.start(publicKey(1), erase: false, in: lab.router)
        XCTAssertEqual(outcome, .removed)
        // Meanwhile the second one was deleted and made again on the computer.
        let again = try ComputerDirectory.Entry(
            identity: AssistantIdentity(id: "assistant-2", generation: "again", key: publicKey(4)),
            character: AssistantCharacter.allCases[2], name: "Name 2", state: .free)
        let listing = try ComputerDirectory(computer: publicKey(1), revision: 2, name: "Same", reason: nil,
                                            entries: directory(1, [2]).entries + [again])
        lab.main.connect(publicKey(1), directory: listing, device: 202)
        await lab.step()
        await lab.step()
        XCTAssertEqual(lab.keys, [2, 3, 2, 4].map(publicKey))
        XCTAssertEqual(lab.reserved, [2, 3, 4].map(publicKey))
        XCTAssertNotNil(lab.router.capture(publicKey(2).hex))
        XCTAssertNotNil(lab.router.capture(publicKey(4).hex))
        XCTAssertNil(lab.router.capture(publicKey(3).hex))
        XCTAssertEqual(lab.router.assistants.first { $0.id == publicKey(3).hex }?.state.isDisconnected, true)
        XCTAssertNil(lab.wake)
    }

    /// One chat can't be opened. The assistants of this computer and of
    /// another one are connected all the same, only that one is left alone.
    @MainActor
    func testUnreadableChatHoldsUpNoOtherAssistant() async throws {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [2, 3, 4]))
        lab.install(publicKey(11)).connect(publicKey(11), directory: directory(11, [12]))
        lab.install(publicKey(2)).stateKnown = false
        lab.install(publicKey(3))
        lab.broken = [publicKey(3)]
        lab.start()
        for _ in 0..<4 where lab.wake != nil { await lab.step((lab.wake?.at ?? lab.now) - lab.now) }
        XCTAssertEqual(Set(lab.keys), [publicKey(4), publicKey(12)])
        // It is tried again meanwhile.
        XCTAssertNotNil(lab.wake)
        lab.broken = []
        await lab.step((lab.wake?.at ?? lab.now) - lab.now)
        await lab.step()
        XCTAssertEqual(lab.keys.last, publicKey(3))
        lab.others[publicKey(2)]?.stateKnown = true
        lab.others[publicKey(2)]?.onChange?()
        await lab.step()
        XCTAssertEqual(lab.keys.last, publicKey(2))
        XCTAssertNil(lab.wake)
    }

    /// While the first place can't be read, it could be anybody's: nobody
    /// gets a second connection.
    @MainActor
    func testUnreadableFirstPlaceStopsNewConnectionsOnly() async throws {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1))
        lab.main.stateKnown = false
        let other = lab.install(publicKey(11))
        other.connect(publicKey(11), directory: directory(11, [12, nil]))
        lab.start()
        XCTAssertNil(lab.wake)
        XCTAssertNotNil(lab.router.capture(publicKey(11).hex))
        lab.main.stateKnown = true
        lab.main.onChange?()
        await lab.step()
        XCTAssertEqual(lab.keys, [publicKey(12)])
    }

    /// Forgotten by itself, it stays away: also without its chat, after a
    /// restart, and if its connection is older than the scan. A new scan of
    /// its computer brings it back.
    @MainActor
    func testAForgottenAssistantStaysAwayUntilItsComputerIsScannedAgain() async throws {
        let lab = EnrollmentLab()
        let older = lab.install(publicKey(3))
        older.connect(publicKey(3), device: 90)
        lab.main.connect(publicKey(1), directory: directory(1, [2, 3]))
        lab.start()
        await lab.step()
        XCTAssertEqual(lab.keys, [publicKey(2)])
        for link in [try XCTUnwrap(lab.others[publicKey(2)]), older] {
            let id = try XCTUnwrap(link.scope?.assistant)
            lab.router.forget(assistantID: id, pairing: link.scope?.device)
            // Its chat is deleted as well: no row is left of it.
            link.assistants = []
            link.onChange?()
            XCTAssertNil(lab.router.capture(id))
            XCTAssertNil(lab.wake)
        }

        let second = EnrollmentLab()
        second.main.noted = lab.main.noted
        second.main.connect(publicKey(1), directory: directory(1, [2, 3, 4]))
        second.start()
        await second.step()
        XCTAssertEqual(second.keys, [publicKey(4)])
        XCTAssertNil(second.wake)

        second.main.connect(publicKey(1), directory: directory(1, [2, 3, 4]), device: 205)
        await second.step()
        await second.step()
        XCTAssertEqual(second.keys, [4, 2, 3].map(publicKey))
        XCTAssertNil(second.wake)
    }

    /// Its phone link was reset on the computer: the same assistant with a
    /// new key. The next list says so. The others don't wait for a restart.
    @MainActor
    func testNewKeyInANewerListReplacesTheOldOneAndHoldsUpNobody() async throws {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [2, 3]))
        lab.start()
        await lab.step()
        await lab.step()
        XCTAssertEqual(lab.keys, [2, 3].map(publicKey))
        // The same list with another key contradicts itself: nothing follows.
        lab.main.connect(publicKey(1), directory: directory(1, [9, 3, 4]))
        XCTAssertNil(lab.wake)
        lab.main.connect(publicKey(1), directory: directory(1, [9, 3, 4], revision: 2))
        await lab.step()
        await lab.step()
        XCTAssertEqual(Set(lab.keys.dropFirst(2)), [publicKey(9), publicKey(4)])
        XCTAssertNotNil(lab.router.capture(publicKey(9).hex))
        XCTAssertNotNil(lab.router.capture(publicKey(4).hex))
        XCTAssertNil(lab.wake)
        // Nor does an older list bring the old key back.
        lab.main.connect(publicKey(1), directory: directory(1, [2, 3, 4, 5]))
        for _ in 0..<5 { lab.main.onChange?() }
        XCTAssertEqual(lab.keys.count, 4)
    }

    /// Two assistants are connected. The newest list of their computer is
    /// changed by `change`. Is the second one still connected after that?
    @MainActor
    private func keepsSecond(_ change: (EnrollmentLab) throws -> Void) async throws -> Bool {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [2, 3]))
        lab.start()
        await lab.step()
        await lab.step()
        XCTAssertNotNil(lab.router.capture(publicKey(3).hex))
        try change(lab)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNotNil(lab.router.capture(publicKey(1).hex))
        XCTAssertNotNil(lab.router.capture(publicKey(2).hex))
        let rows = lab.router.assistants.filter { $0.id == publicKey(3).hex }
        XCTAssertEqual(rows.count, 1, "its chat stays in any case")
        XCTAssertEqual(rows.first?.state.isDisconnected, lab.router.capture(publicKey(3).hex) == nil)
        return lab.router.capture(publicKey(3).hex) != nil
    }

    /// Deleted on the computer, or by another phone: it can't say goodbye.
    @MainActor
    func testAnAssistantMissingInTheNewestListIsNoLongerConnected() async throws {
        let gone = try await keepsSecond { $0.main.connect(publicKey(1), directory: directory(1, [2], revision: 2)) }
        XCTAssertFalse(gone)
    }

    /// Nothing but a newer list that was just answered says so.
    @MainActor
    func testAnAssistantStaysConnectedWithoutProofThatItWasDeleted() async throws {
        let shorter = directory(1, [2], revision: 2)
        let remembered = try await keepsSecond {
            $0.main.report?.directory = nil
            $0.main.report?.known = shorter
            $0.main.onChange?()
        }
        XCTAssertTrue(remembered, "a list from before")
        let keyless = try await keepsSecond { $0.main.connect(publicKey(1), directory: directory(1, [2, nil], revision: 2)) }
        XCTAssertTrue(keyless, "its key is not known just now")
        let reset = try await keepsSecond { $0.main.connect(publicKey(1), directory: directory(1, [2, 9], revision: 2)) }
        XCTAssertTrue(reset, "it has another key since its link was reset")
        let behind = try await keepsSecond {
            $0.main.connect(publicKey(1), directory: directory(1, [2, 3], revision: 5))
            $0.main.connect(publicKey(1), directory: directory(1, [2], revision: 4))
        }
        XCTAssertTrue(behind, "the computer has mentioned a newer list")
        let foreign = try await keepsSecond {
            $0.others[publicKey(3)]?.report?.computer = publicKey(8)
            $0.main.connect(publicKey(1), directory: shorter)
        }
        XCTAssertTrue(foreign, "it belongs to another computer")

        // Scanned by itself, and in no list of this computer so far.
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, []))
        let own = lab.install(publicKey(7))
        own.connect(publicKey(7), device: 90)
        lab.start()
        own.belongs(to: directory(1, []), as: try AssistantIdentity(id: "new", generation: "new", key: publicKey(7)))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNotNil(lab.router.capture(publicKey(7).hex))
    }

    /// Made again under the same name, it is a new assistant with a chat of
    /// its own. A connection that can't be ended just now is ended later.
    @MainActor
    func testARecreatedAssistantGetsItsOwnChatAndAFailedEndIsTriedAgain() async throws {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [2]))
        lab.start()
        await lab.step()
        lab.refusing = [publicKey(2)]
        let again = try ComputerDirectory.Entry(
            identity: AssistantIdentity(id: "assistant-1", generation: "again", key: publicKey(4)),
            character: AssistantCharacter.allCases[1], name: "Name 1", state: .free)
        lab.main.connect(publicKey(1), directory: try ComputerDirectory(computer: publicKey(1), revision: 2, name: "Same",
            reason: nil, entries: directory(1, []).entries + [again]))
        for _ in 0..<20 { await Task.yield() }
        await lab.step()
        XCTAssertEqual(lab.keys, [2, 4].map(publicKey))
        XCTAssertNotNil(lab.router.capture(publicKey(2).hex))
        XCTAssertEqual(lab.wake?.at, lab.now + 5)
        lab.refusing = []
        await lab.step(5)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(lab.router.capture(publicKey(2).hex))
        XCTAssertNotNil(lab.router.capture(publicKey(4).hex))
        XCTAssertEqual(lab.router.assistants.count, 3)
        XCTAssertEqual(lab.keys.count, 2)
        XCTAssertNil(lab.wake)
    }

    /// What was being written is stored first. While it can't be, the
    /// connection stays, and both are tried again.
    @MainActor
    func testADeletedAssistantsDraftIsStoredBeforeItsConnectionEnds() async throws {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [2]))
        lab.start()
        await lab.step()
        let extra = try XCTUnwrap(lab.others[publicKey(2)])
        extra.draftKept = false
        lab.main.connect(publicKey(1), directory: directory(1, [], revision: 2))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNotNil(lab.router.capture(publicKey(2).hex))
        XCTAssertEqual(extra.ends, ["draft"])
        extra.draftKept = true
        await lab.step(5)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(lab.router.capture(publicKey(2).hex))
        XCTAssertEqual(extra.ends, ["draft", "draft", "ended"])
        XCTAssertNil(lab.wake)
    }

    private func deletion(of identity: AssistantIdentity) throws -> AssistantOperation {
        try AssistantOperation(operationID: "last", computer: publicKey(1), target: identity, revision: 1,
                               action: .delete(confirmedName: "Name"))
    }

    /// Two assistants are connected, and the newest list doesn't have the
    /// second one. `know` is what this phone knows of its own last change.
    /// What became of the second one's connection and chat?
    @MainActor
    private func endOfSecond(_ know: (inout AssistantDesk.Report, AssistantIdentity) throws -> Void) async throws -> [String] {
        let lab = EnrollmentLab()
        let before = directory(1, [2, 3])
        lab.main.connect(publicKey(1), directory: before)
        lab.start()
        await lab.step()
        await lab.step()
        var report = try XCTUnwrap(lab.main.report)
        try know(&report, before.entries[2].identity)
        report.directory = directory(1, [2], revision: 2)
        lab.main.report = report
        lab.main.onChange?()
        for _ in 0..<20 { await Task.yield() }
        let second = try XCTUnwrap(lab.others[publicKey(3)])
        XCTAssertEqual(lab.main.ends, [])
        XCTAssertEqual(lab.others[publicKey(2)]?.ends, [])
        XCTAssertEqual(lab.router.assistants.contains { $0.id == publicKey(3).hex }, second.ends != ["erased"])
        return second.ends
    }

    /// The computer said that it deleted what this phone asked it to: the
    /// chat goes too, with what is in its composer.
    @MainActor
    func testAnAssistantDeletedHereTakesItsChatWithIt() async throws {
        let end = try await endOfSecond { report, second in
            report.receipt = try AssistantOperationResult(for: self.deletion(of: second), code: .applied, revision: 2)
        }
        XCTAssertEqual(end, ["erased"])
    }

    @MainActor
    func testTheChatStaysUnlessItsDeletionHereWasConfirmed() async throws {
        let stays = ["draft", "ended"]
        let elsewhere = try await endOfSecond { _, _ in }
        XCTAssertEqual(elsewhere, stays, "deleted elsewhere, or missing in an older backup")
        for code in [AssistantOperationResult.Code.failed, .stopFailed, .stale, .busy] {
            let refused = try await endOfSecond { report, second in
                report.receipt = try AssistantOperationResult(for: self.deletion(of: second), code: code)
            }
            XCTAssertEqual(refused, stays, code.rawValue)
        }
        let unknown = try await endOfSecond { report, second in report.unsure = try self.deletion(of: second) }
        XCTAssertEqual(unknown, stays, "the computer can't say what became of the deletion")
        let namesake = try await endOfSecond { report, second in
            let earlier = try AssistantIdentity(id: second.id, generation: "earlier", key: publicKey(9))
            report.receipt = try AssistantOperationResult(for: self.deletion(of: earlier), code: .applied, revision: 2)
        }
        XCTAssertEqual(namesake, stays, "an earlier one of the same name was deleted here")
        let renamed = try await endOfSecond { report, second in
            let change = try AssistantOperation(operationID: "last", computer: publicKey(1), target: second, revision: 1,
                                                action: .edit(name: "New", character: nil))
            report.receipt = try AssistantOperationResult(for: change, code: .applied, revision: 2)
        }
        XCTAssertEqual(renamed, stays, "it was renamed here")
    }

    /// The list can be here before the answer, which is waited for. One made
    /// again under the same name is another assistant, with its own chat.
    @MainActor
    func testTheAnswerToADeletionHereDecidesAboutItsChat() async throws {
        let lab = EnrollmentLab()
        let before = directory(1, [2, 3])
        lab.main.connect(publicKey(1), directory: before)
        lab.start()
        await lab.step()
        await lab.step()
        let asked = try deletion(of: before.entries[2].identity)
        let again = try ComputerDirectory.Entry(
            identity: AssistantIdentity(id: "assistant-2", generation: "again", key: publicKey(4)),
            character: AssistantCharacter.allCases[2], name: "Name 2", state: .free)
        lab.main.report?.pending = asked
        lab.main.report?.directory = try ComputerDirectory(computer: publicKey(1), revision: 2, name: "Same", reason: nil,
                                                           entries: directory(1, [2]).entries + [again])
        lab.main.onChange?()
        for _ in 0..<20 { await Task.yield() }
        let second = try XCTUnwrap(lab.others[publicKey(3)])
        XCTAssertNotNil(lab.router.capture(publicKey(3).hex))
        XCTAssertEqual(second.ends, [])

        lab.main.report?.pending = nil
        lab.main.report?.receipt = try AssistantOperationResult(for: asked, code: .applied, revision: 2)
        lab.main.onChange?()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(second.ends, ["erased"])
        await lab.step()
        XCTAssertNotNil(lab.router.capture(publicKey(4).hex))
        XCTAssertEqual(lab.others[publicKey(4)]?.ends, [])
        XCTAssertEqual(Set(lab.router.assistants.map(\.id)), Set([1, 2, 4].map { publicKey($0).hex }))
    }

    /// The app was closed right after the answer. What it saved is there at
    /// the next start, and so is the list then.
    @MainActor
    func testADeletionHereIsFinishedAtTheNextStart() async throws {
        let before = directory(1, [2, 3])
        let owner = AssistantJournal.Owner(scope: ChatScope(assistant: publicKey(1).hex, device: publicKey(200).hex, wipe: 0),
                                           pairing: 1)
        var journal = AssistantJournal(owner: owner)
        try journal.observe(before)
        journal.receipt = try AssistantOperationResult(for: deletion(of: before.entries[2].identity), code: .applied, revision: 2)
        journal.advance(to: 2)
        let saved = try journal.encoded()

        let lab = EnrollmentLab()
        lab.main.noted[publicKey(200).hex] = [publicKey(2).hex, publicKey(3).hex]
        lab.main.connect(publicKey(1), journal: try AssistantJournal(owner: owner, encoded: saved))
        for (index, key) in [2, 3].enumerated() {
            let extra = lab.install(publicKey(key))
            extra.connect(publicKey(key), device: 210 + key)
            extra.belongs(to: before, as: before.entries[index + 1].identity)
        }
        lab.start()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNotNil(lab.router.capture(publicKey(3).hex))
        lab.main.report?.directory = directory(1, [2], revision: 2)
        lab.main.onChange?()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(lab.others[publicKey(3)]?.ends, ["erased"])
        XCTAssertEqual(Set(lab.router.assistants.map(\.id)), Set([1, 2].map { publicKey($0).hex }))
    }

    @MainActor
    func testARefusedAIChoiceDoesNotKeepOtherAssistantsAway() async throws {
        let lab = EnrollmentLab()
        let listing = directory(1, [2, 3])
        lab.main.connect(publicKey(1), directory: listing)
        func answer(_ action: AssistantOperation.Action, revision: Int64?) throws -> AssistantOperationResult {
            let target = action.kind == .pick ? listing.entries[0].identity : listing.entries[1].identity
            return try AssistantOperationResult(for: AssistantOperation(operationID: "last", computer: publicKey(1),
                target: target, revision: revision, action: action), code: .revoked)
        }
        let choice = try PickerSelection(provider: "chatgpt", model: "large", effort: .minimal)
        lab.main.report?.receipt = try answer(.pick(.init(basis: String(repeating: "a", count: 64), selection: choice)),
                                              revision: nil)
        lab.start()
        await lab.step()
        XCTAssertEqual(lab.keys, [publicKey(2)])
        // Refused as a whole, this phone is not asked for more.
        lab.main.report?.receipt = try answer(.edit(name: "New", character: nil), revision: 1)
        lab.main.onChange?()
        XCTAssertNil(lab.wake)
        XCTAssertNil(lab.router.capture(publicKey(3).hex))
    }

    /// One assistant could not be removed. After a new scan it stays as it
    /// is, and doesn't keep the others away.
    @MainActor
    func testAssistantThatARemovalLeftStaysAndTheOthersComeBack() async {
        let lab = EnrollmentLab()
        let listing = directory(1, [2, 3])
        lab.main.connect(publicKey(1), directory: listing)
        lab.start()
        await lab.step()
        await lab.step()
        let left = lab.router.capture(publicKey(3).hex)
        XCTAssertNotNil(left)
        lab.refusing = [publicKey(3)]
        let outcome = await lab.router.removals.start(publicKey(1), erase: true, in: lab.router)
        XCTAssertEqual(outcome, .unfinished)
        XCTAssertNil(lab.router.capture(publicKey(1).hex))
        XCTAssertFalse(lab.router.isRemoving(publicKey(1).hex))

        lab.main.connect(publicKey(1), directory: listing, device: 202)
        XCTAssertTrue(lab.router.removals.entries.isEmpty)
        lab.refusing = []
        await lab.step()
        XCTAssertEqual(lab.keys, [2, 3, 2].map(publicKey))
        XCTAssertNotNil(lab.router.capture(publicKey(2).hex))
        lab.router.foreground()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(lab.router.capture(publicKey(3).hex), left)
        XCTAssertNil(lab.wake)
    }

    @MainActor
    func testInterruptedAuthorizationCannotSwitchBackToFormerDevice() async throws {
        let lab = EnrollmentLab()
        let listing = directory(1, [2])
        lab.main.connect(publicKey(1), directory: listing)
        let original = try XCTUnwrap(lab.main.report?.access)
        lab.duringTransfer = { [unowned lab] _, intent in
            lab.main.connect(publicKey(1), directory: listing, device: 202)
            XCTAssertTrue(intent.cancelled)
            lab.main.connect(publicKey(1), directory: listing)
            return false
        }
        lab.start()
        await lab.step()
        XCTAssertNil(lab.wake)
        let denied = await lab.router.enrollAssistant(listing.entries[1].identity, using: original)
        XCTAssertFalse(denied)
        lab.duringTransfer = nil
        lab.main.connect(publicKey(1), directory: listing, device: 202)
        await lab.step(5)
        XCTAssertNotNil(lab.router.capture(publicKey(2).hex))
    }

    @MainActor
    func testWaitingUnpairOnSiblingAndLocalCommandPauseOnlyTheirComputer() async throws {
        let lab = EnrollmentLab()
        lab.main.connect(publicKey(1), directory: directory(1, [2, 3]))
        let sibling = lab.install(publicKey(2))
        sibling.connect(publicKey(2))
        lab.install(publicKey(11)).connect(publicKey(11), directory: directory(11, [12]))
        let tag = UUID()
        let command = PhoneCommand.unpair(name: "Same", erase: false)
        let press = RemoteView.Press(id: tag, ask: .command(command), at: .distantPast, outcome: .waiting)
        lab.duringTransfer = { _, intent in
            sibling.view.presses = [press]
            sibling.onChange?()
            XCTAssertTrue(intent.cancelled)
            return false
        }
        lab.start()
        await lab.step()
        lab.duringTransfer = nil
        await lab.step()
        XCTAssertEqual(lab.keys, [publicKey(3), publicKey(12)])
        XCTAssertNil(lab.wake)
        sibling.view.presses = []
        sibling.onChange?()
        lab.main.commandTag = tag
        XCTAssertEqual(lab.router.run(command, assistantID: publicKey(1).hex), tag)
        lab.now += 30
        XCTAssertNil(lab.wake)
        lab.main.view.presses = [press]
        lab.main.view.presses[0].outcome = .unsure
        lab.main.onChange?()
        XCTAssertNil(lab.wake)
        lab.main.view.presses[0].outcome = .notSent
        lab.main.onChange?()
        await lab.step()
        XCTAssertEqual(lab.keys.last, publicKey(3))
    }
}
