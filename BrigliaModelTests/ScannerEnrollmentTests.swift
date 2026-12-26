import BrigliaLink
import XCTest

/// A host at both routing seams. Authorization can yield to a scanner
/// gesture before returning, and the scanner ticket needs a separate report.
private final class ScanPeer: EnrollmentPeer, ComputerRemovalEndpoint {
    let key: LinkPublicKey
    let gate: ScannerConsent
    var onChange: (() -> Void)?
    var stateKnown = true
    var scope: ChatScope?
    var generation = 0
    var owner: AssistantLinkRouter.Target?
    var report: AssistantDesk.Report?
    var pairing: PairingWait?
    var pairingRemoved: String?
    var notice: String?
    var ticket: PairingTicket?
    var reply: ((PairingProblem?) -> Void)?
    var starts = 0
    var cancellations = 0
    var transfers = 0
    var pendingEnrollmentDevice: String?
    var withdrawals: [String] = []
    var duringAuthorization: (@MainActor (EnrollmentIntent) -> Void)?
    /// What a removal does here first. False: not now.
    var removing: (@MainActor () async -> Bool)?

    init(_ number: UInt8, _ gate: ScannerConsent) throws {
        key = try LinkSecretKey(bytes: Array(repeating: 0, count: 31) + [number]).publicKey
        self.gate = gate
    }

    var assistants: [Assistant] {
        guard scope != nil else { return [] }
        return [Assistant(id: key.hex, name: "Same", computer: "", version: "", state: .idle,
                          unread: 0, preview: "", accent: .sage)]
    }

    func connect(_ device: String) {
        scope = ChatScope(assistant: key.hex, device: device, wipe: 0)
        pairing = nil
        onChange?()
    }

    func disconnect() {
        scope = nil
        report = nil
        onChange?()
    }

    @MainActor
    func remove(assistant: String, pairing: String, erase: Bool) async -> Bool {
        if let removing, await !removing() { return false }
        if scope?.device == pairing { disconnect() }
        return true
    }

    /// The assistants connected in a pairing of this computer.
    var noted: [String: Set<String>] = [:]
    var connectedAssistants: Set<String>? { scope.map { noted[$0.device] ?? [] } }
    @MainActor func keepDraft() async -> Bool { true }
    func noteConnected(_ assistant: AssistantIdentity, computer: LinkPublicKey, device: String) {
        if let key = assistant.key { noted[device, default: []].insert(key.hex) }
    }

    var enrollmentLive: Bool { scope != nil }
    var enrollmentVacant: Bool { scope == nil && pairing == nil }

    @MainActor
    func transfer(_ target: AssistantIdentity, using access: AssistantDesk.Access,
                  to destination: EnrollmentPeer, intent: EnrollmentIntent) async -> Bool {
        guard let extra = destination as? ScanPeer, extra.key == target.key,
              access == report?.access, !intent.cancelled else { XCTFail(); return false }
        transfers += 1
        report?.enrolling = target
        onChange?()
        defer { report?.enrolling = nil; onChange?() }
        duringAuthorization?(intent)
        guard !intent.cancelled else { return false }
        extra.connect("inherited")
        return true
    }

    func withdrawEnrollment(device: String) {
        XCTAssertEqual(pendingEnrollmentDevice, device)
        withdrawals.append(device)
        pendingEnrollmentDevice = nil
        pairing = nil
        onChange?()
    }

    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) {
        let issued = PairingTicket()
        guard gate.bind(code, ticket: issued, cancel: { [weak self] in
            issued.revoke()
            if self?.ticket === issued { self?.cancelPairing() }
        }) else { completion(.withdrawn); return }
        starts += 1
        ticket = issued
        reply = completion
        pairing = PairingWait(name: "Same", expires: Date(timeIntervalSince1970: 200))
        onChange?()
    }

    func cancelPairing() {
        cancellations += 1
        ticket?.revoke()
        pairing = nil
        onChange?()
    }

    func pairingID(for id: String) -> String? { scope?.device }
    func chatID(for id: String) -> String? { scope.map(ChatFront.identity) }
    func composerGeneration(for id: String) -> Int { generation }
    func assistantOperations(for id: String) -> AssistantDesk.Report? { report }
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? { UUID() }
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? { UUID() }
    func dismissPairingRemoved() {}
    func dismissNotice() {}
    func forget(assistantID: String, pairing: String?) { XCTFail() }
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
    func send(_ draft: Draft, to id: String) {}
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
    func remote(for id: String) -> RemoteView? { nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? { nil }
    func refreshRemote(assistantID: String) {}
    func hostPicker(open: Bool, assistantID: String) {}
    func hostRetry(assistantID: String) {}
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { nil }
}

/// Only the underlying main queue and enrollment clock are manual. The
/// router installs the same scanner scheduling path as the application.
@MainActor
private final class ScanInstallation {
    let gate = ScannerConsent()
    let main: ScanPeer
    let extra: ScanPeer
    let scanned: ScanPeer
    var catalog: [LinkSlot] = [.legacy]
    var reservations: [LinkPublicKey] = []
    var approvals = 0
    var now: Int64 = 100
    var turns: [@MainActor () -> Void] = []
    var alarm: (id: Int, at: Int64, fire: @MainActor () async -> Void)?
    var alarms = 0
    let removals = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    deinit { try? FileManager.default.removeItem(at: removals) }

    init() throws {
        main = try ScanPeer(1, gate)
        extra = try ScanPeer(2, gate)
        scanned = try ScanPeer(3, gate)
        main.connect("original")
        var desk = AssistantDesk()
        desk.restore(AssistantJournal(owner: .init(scope: try XCTUnwrap(main.scope), pairing: 1)))
        desk.refresh()
        main.report = desk.report
        main.report?.refreshing = false
        main.report?.directory = try ComputerDirectory(computer: main.key, revision: 1, name: "Computer",
            reason: nil, entries: [
                .init(identity: .init(id: "default", generation: "main", key: main.key),
                      character: .bree, name: "Main", state: .free),
                .init(identity: .init(id: "extra", generation: "second", key: extra.key),
                      character: .ginger, name: "Extra", state: .free)
            ])
        _ = store
        router.observeActiveOwners()
    }

    lazy var router = AssistantLinkRouter(factory: .init(slots: { [unowned self] in catalog },
        open: { [unowned self] slot in
            let host = slot == .legacy ? main : (slot.assistant == extra.key ? extra : scanned)
            return .init(link: host, activeOwner: { host.owner = $0 })
        }, association: { [unowned self] key in
            if key == main.key { return .legacy }
            XCTAssertEqual(key, scanned.key)
            return catalog.contains(.additional(key)) ? .additional(key) : nil
        }, reserve: { [unowned self] key in
            XCTAssertFalse(catalog.contains(.additional(key)))
            reservations.append(key)
            catalog.append(.additional(key))
            return .additional(key)
        }, enrollmentAssociation: { [unowned self] key in
            XCTAssertEqual(key, extra.key)
            return catalog.contains(.additional(key)) ? .additional(key) : nil
        }, removals: removals), now: { [unowned self] in now }, consent: { [unowned self] offer in
            approvals += 1
            return gate.consume(offer)
        }, scanner: gate, schedule: { [unowned self] in turns.append($0) })
    lazy var store = AppStore(link: router, isLive: true, scannerConsent: gate)

    func start() {
        router.observeEnrollment { [unowned self] delay, fire in
            XCTAssertNil(alarm)
            alarms += 1
            let id = alarms
            alarm = (id, now + delay, fire)
            return { [weak self] in if self?.alarm?.id == id { self?.alarm = nil } }
        }
    }

    func fire() async throws {
        let next = try XCTUnwrap(alarm)
        XCTAssertEqual(next.at, now)
        alarm = nil
        await next.fire()
    }

    func turn(_ index: Int = 0) throws {
        let work = try XCTUnwrap(turns.indices.contains(index) ? turns.remove(at: index) : nil)
        work()
    }

    func review(_ scanner: PairingScanner, camera: Bool = false, key: LinkPublicKey? = nil,
                current: @escaping () -> Bool = { true }) throws -> UUID {
        scanner.open(store, isCurrent: current)
        scanner.read(try code(key ?? scanned.key, camera: camera), input: scanner.input, camera: camera)
        return try XCTUnwrap(scanner.review?.id)
    }

    func code(_ key: LinkPublicKey, camera: Bool) throws -> String {
        try PairingOffer(assistant: key, relays: ["wss://relay.example"], secret: Array(repeating: camera ? 1 : 2, count: 16),
                         name: "Same", expiresAt: 200).payload()
    }
}

final class ScannerEnrollmentTests: XCTestCase {
    @MainActor
    func testActivationOnceAndPassiveEnrollmentLeaveUnconfirmedCameraReviewAlone() async throws {
        let app = try ScanInstallation()
        let origin = try XCTUnwrap(app.store.target)
        let selection = app.store.selection
        let scanner = PairingScanner(now: { 100 })
        let review = try app.review(scanner, camera: true)
        XCTAssertNil(app.alarm)
        app.start()
        app.start()
        XCTAssertEqual(app.alarms, 1)
        try await app.fire()
        app.start()
        XCTAssertEqual(app.alarms, 1)
        XCTAssertEqual(app.main.transfers, 1)
        XCTAssertEqual(app.reservations, [app.extra.key])
        XCTAssertEqual(app.extra.owner?.pairing, "inherited")
        XCTAssertEqual(app.approvals, 0)
        XCTAssertNil(app.gate.active)
        XCTAssertEqual(scanner.review?.id, review)
        XCTAssertFalse(scanner.asking)
        XCTAssertEqual(app.store.selection, selection)
        XCTAssertEqual(app.store.target, origin)
        XCTAssertTrue(app.turns.isEmpty)
        scanner.connect(review)
        try app.turn()
        XCTAssertEqual(app.approvals, 1)
        XCTAssertEqual(app.scanned.starts, 1)
    }

    @MainActor
    func testUnconfirmedTypedOfferAndDirectCallsCannotInterruptAuthorization() async throws {
        let app = try ScanInstallation()
        let scanner = PairingScanner(now: { 100 })
        let review = try app.review(scanner)
        let selection = app.store.selection
        let code = try PairingOffer(assistant: app.scanned.key, relays: ["wss://relay.example"],
                                    secret: Array(repeating: 2, count: 16), name: "Same", expiresAt: 200).payload()
        app.main.duringAuthorization = { [unowned app] intent in
            var refusals: [PairingProblem] = []
            app.store.pair(code: code) { if let problem = $0 { refusals.append(problem) } }
            app.router.pair(code: code) { if let problem = $0 { refusals.append(problem) } }
            XCTAssertEqual(refusals, [.withdrawn, .withdrawn])
            XCTAssertFalse(intent.cancelled)
            XCTAssertNil(app.gate.active)
        }
        app.start()
        try await app.fire()
        XCTAssertEqual(app.reservations, [app.extra.key])
        XCTAssertEqual(app.extra.owner?.pairing, "inherited")
        XCTAssertEqual(app.store.selection, selection)
        XCTAssertTrue(app.turns.isEmpty)
        XCTAssertEqual(scanner.review?.id, review)
        XCTAssertEqual(app.scanned.starts, 0)
    }

    @MainActor
    func testCancellationRearmsConsumedAlarmWithoutAnyReview() async throws {
        let app = try ScanInstallation()
        app.start()
        let scanner = PairingScanner(now: { 100 })
        scanner.connect(try app.review(scanner))
        // The original wake arrives while the manual attempt owns the router.
        try await app.fire()
        XCTAssertNil(app.alarm)
        app.store.cancelPairing()
        XCTAssertNil(app.gate.active)
        XCTAssertNil(scanner.review)
        XCTAssertEqual(app.turns.count, 2)
        try app.turn()
        XCTAssertNil(app.alarm)
        XCTAssertTrue(app.reservations.isEmpty)
        try app.turn()
        try await app.fire()
        XCTAssertEqual(app.extra.owner?.pairing, "inherited")
        XCTAssertEqual(app.reservations, [app.extra.key])
        XCTAssertEqual(app.scanned.starts, 0)
        XCTAssertEqual(app.approvals, 1)
    }

    @MainActor
    func testDeferredHandoffSurvivesEarlierAndLaterCommandWakesExactlyOnce() async throws {
        let app = try ScanInstallation()
        let origin = try XCTUnwrap(app.store.target)
        let scanner = PairingScanner(now: { 100 })
        let review = try app.review(scanner)
        let command = PhoneCommand.unpair(name: "Other", erase: false)
        app.main.duringAuthorization = { [unowned app] intent in
            scanner.connect(review)
            XCTAssertTrue(intent.cancelled)
            XCTAssertTrue(app.gate.active === scanner)
            XCTAssertTrue(app.turns.isEmpty)
            XCTAssertNotNil(app.router.run(command, assistantID: origin.assistant))
        }
        app.start()
        try await app.fire()
        XCTAssertEqual(app.turns.count, 2)
        XCTAssertNotNil(app.router.act(.command(command), assistantID: origin.assistant, chat: origin.chat))
        XCTAssertEqual(app.turns.count, 3)
        try app.turn(2)
        try app.turn()
        XCTAssertEqual(app.reservations, [app.extra.key])
        XCTAssertNil(app.scanned.ticket)
        XCTAssertNil(app.alarm)

        let handoff = try XCTUnwrap(app.turns.first)
        try app.turn()
        handoff()
        scanner.connect(review)
        XCTAssertEqual(app.reservations, [app.extra.key, app.scanned.key])
        XCTAssertEqual(app.approvals, 1)
        XCTAssertEqual(app.scanned.starts, 1)
        XCTAssertEqual(app.store.target, origin)
        app.scanned.ticket?.made("fresh")
        app.scanned.reply?(nil)
        XCTAssertNil(scanner.ready)
        app.scanned.connect("fresh")
        let row = try XCTUnwrap(scanner.ready)
        XCTAssertEqual(app.store.target, origin)
        XCTAssertTrue(scanner.finish(row))
        XCTAssertFalse(scanner.finish(row))
        XCTAssertEqual(app.store.target, row)
        XCTAssertEqual(app.scanned.owner?.pairing, "fresh")
        XCTAssertEqual(app.main.owner?.pairing, origin.pairing)
        XCTAssertNil(app.gate.active)
        try app.turn() // completion's ordinary resume
        XCTAssertTrue(app.turns.isEmpty)
    }

    @MainActor
    func testCancelledDeferredReviewCannotTakeReplacementOrItsTicket() async throws {
        let app = try ScanInstallation()
        let first = PairingScanner(now: { 100 })
        let second = PairingScanner(now: { 100 })
        let old = try app.review(first, camera: true)
        let stale = try app.review(second)
        app.main.duringAuthorization = { [unowned app] intent in
            first.connect(old)
            XCTAssertTrue(intent.cancelled)
            first.close()
            second.connect(stale)
            XCTAssertEqual(second.problem, .withdrawn)
            do { second.connect(try app.review(second)) }
            catch { XCTFail("Expected a fresh review") }
            XCTAssertTrue(app.gate.active === second)
            XCTAssertEqual(app.turns.count, 1) // cancellation only
        }
        app.start()
        try await app.fire()
        try app.turn()
        XCTAssertEqual(app.reservations, [app.extra.key])
        try app.turn()
        XCTAssertEqual(app.approvals, 2)
        XCTAssertEqual(app.scanned.starts, 1)
        let ticket = try XCTUnwrap(app.scanned.ticket)
        first.withdraw()
        XCTAssertFalse(ticket.isRevoked)
        second.close()
        XCTAssertTrue(ticket.isRevoked)
        XCTAssertEqual(app.scanned.cancellations, 1)
        ticket.made("late")
        app.scanned.reply?(nil)
        XCTAssertNil(second.ready)
        XCTAssertEqual(app.store.currentID, app.main.key.hex)
        try app.turn()
        XCTAssertEqual(app.alarm?.at, 105)
    }

    @MainActor
    func testLostReviewOwnerDuringAuthorizationReleasesAttemptWithoutFallback() async throws {
        let app = try ScanInstallation()
        app.main.duringAuthorization = { [unowned app] intent in
            // Drop the only owner before the deferred start can be scheduled.
            let scanner = PairingScanner(now: { 100 })
            do { scanner.connect(try app.review(scanner)) }
            catch { XCTFail("Expected a review") }
            XCTAssertTrue(intent.cancelled)
            XCTAssertTrue(app.gate.active === scanner)
        }
        app.start()
        try await app.fire()
        XCTAssertNil(app.gate.active)
        XCTAssertFalse(app.router.enrollmentSuspended)
        try app.turn()
        XCTAssertEqual(app.reservations, [app.extra.key])
        XCTAssertEqual(app.alarm?.at, 105)
        let fresh = PairingScanner(now: { 100 })
        fresh.connect(try app.review(fresh))
        try app.turn()
        XCTAssertEqual(app.scanned.starts, 1)
        XCTAssertEqual(app.approvals, 2)
    }

    @MainActor
    func testSelectionBackgroundAndSessionChangeWhileWaitingDiscardDeferredScan() async throws {
        enum Change: CaseIterable { case select, background, replace }
        for change in Change.allCases {
            let app = try ScanInstallation()
            let origin = try XCTUnwrap(app.store.target)
            let scanner = PairingScanner(now: { 100 })
            let review = try app.review(scanner)
            app.main.duringAuthorization = { [unowned app] intent in
                scanner.connect(review)
                XCTAssertTrue(intent.cancelled)
                switch change {
                case .select:
                    XCTAssertTrue(app.store.selectChat(origin))
                case .background:
                    app.gate.active?.close()
                    app.router.background()
                case .replace:
                    app.main.generation += 1
                    app.main.onChange?()
                    XCTAssertNotEqual(app.store.target, origin)
                }
                XCTAssertNil(app.gate.active)
            }
            app.start()
            try await app.fire()
            XCTAssertFalse(scanner.asking)
            XCTAssertEqual(app.turns.count, 1)
            try app.turn()
            if change == .background {
                XCTAssertNil(app.alarm)
                app.router.foreground()
            }
            app.main.duringAuthorization = nil
            app.now += 5
            try await app.fire()
            XCTAssertEqual(app.extra.owner?.pairing, "inherited")
            XCTAssertEqual(app.scanned.starts, 0)
            XCTAssertEqual(app.reservations, [app.extra.key])
            XCTAssertEqual(app.store.currentID, app.main.key.hex)
        }
    }

    @MainActor
    func testSupersededPresentationBeforeQueuedStartCannotReserveOrSelect() async throws {
        for deferred in [false, true] {
            let app = try ScanInstallation()
            let origin = app.store.target
            var presented = true
            let scanner = PairingScanner(now: { 100 })
            let review = try app.review(scanner, camera: true, current: { presented })
            app.start()
            if deferred {
                app.main.duringAuthorization = { _ in scanner.connect(review) }
                try await app.fire()
            } else {
                scanner.connect(review)
            }
            presented = false
            try app.turn()
            XCTAssertNil(app.gate.active)
            XCTAssertFalse(scanner.asking)
            XCTAssertFalse(app.reservations.contains(app.scanned.key))
            XCTAssertEqual(app.scanned.starts, 0)
            XCTAssertEqual(app.store.target, origin)
            try app.turn()
            XCTAssertNotNil(app.alarm)
        }
    }

    @MainActor
    func testLateEnrollmentWaitIsWithdrawnOnlyByItsDeviceAndNeverOwnsScanner() async throws {
        let app = try ScanInstallation()
        let scanner = PairingScanner(now: { 100 })
        let review = try app.review(scanner)
        app.main.duringAuthorization = { [unowned app] intent in
            scanner.connect(review)
            XCTAssertTrue(intent.cancelled)
            app.extra.pendingEnrollmentDevice = "late"
            app.extra.pairing = PairingWait(name: "Same", expires: Date(timeIntervalSince1970: 200))
            app.extra.onChange?()
            XCTAssertNil(app.store.pairing)
        }
        app.start()
        try await app.fire()
        XCTAssertEqual(app.extra.withdrawals, ["late"])
        XCTAssertTrue(app.gate.active === scanner)
        try app.turn()
        XCTAssertNotNil(app.store.pairing)
        app.store.cancelPairing()
        XCTAssertEqual(app.scanned.cancellations, 1)
        XCTAssertEqual(app.extra.cancellations, 0)
        XCTAssertEqual(app.extra.withdrawals, ["late"])
        XCTAssertNil(app.store.pairing)
    }

    /// The user removes a computer and scans it again before that is done.
    @MainActor
    func testScanDuringARemovalWaitsAndGoesOnByItself() async throws {
        for camera in [true, false] {
            let app = try ScanInstallation()
            var finish: CheckedContinuation<Void, Never>?
            app.main.removing = {
                await withCheckedContinuation { finish = $0 }
                return true
            }
            let removal = Task { @MainActor in await app.router.removals.start(app.main.key, erase: true, in: app.router) }
            for _ in 0..<1_000 where finish == nil { await Task.yield() }
            let done = try XCTUnwrap(finish)

            let code = try app.code(app.main.key, camera: camera)
            let scanner = PairingScanner(now: { 100 })
            scanner.open(app.store)
            scanner.read(code, input: scanner.input, camera: camera)
            XCTAssertEqual(scanner.problem, .removing)
            XCTAssertNil(scanner.review)
            var refusal: PairingProblem?
            app.router.pair(code: code) { refusal = $0 }
            XCTAssertEqual(refusal, .removing)
            for _ in 0..<20 { await Task.yield() }
            scanner.checkReview()
            XCTAssertEqual(scanner.problem, .removing)
            XCTAssertEqual(app.approvals, 0)

            done.resume()
            let outcome = await removal.value
            XCTAssertEqual(outcome, .removed)
            scanner.checkReview()
            XCTAssertNil(scanner.problem)
            scanner.connect(try XCTUnwrap(scanner.review?.id))
            try app.turn()
            XCTAssertEqual(app.main.starts, 1)
            XCTAssertEqual(app.approvals, 1)
        }
    }

    /// Its chat can't be deleted just now. That must not keep the user from
    /// connecting the computer again, and afterwards the chat stays.
    @MainActor
    func testScanIsNotHeldUpByARemovalThatCannotBeFinishedNow() async throws {
        let app = try ScanInstallation()
        var tries = 0
        app.main.removing = { [unowned app] in
            tries += 1
            if app.main.scope != nil { app.main.disconnect() }
            return false
        }
        let outcome = await app.router.removals.start(app.main.key, erase: true, in: app.router)
        XCTAssertEqual(outcome, .unfinished)
        let scanner = PairingScanner(now: { 100 })
        scanner.open(app.store)
        scanner.read(try app.code(app.main.key, camera: true), input: scanner.input, camera: true)
        XCTAssertEqual(scanner.problem, .removing)
        let seen = app.store.revision
        // The scan tries it once more.
        for _ in 0..<1_000 where tries < 2 || app.router.removals.isAtWork(on: app.main.key.hex, app.router) { await Task.yield() }
        XCTAssertEqual(tries, 2)
        XCTAssertNotEqual(app.store.revision, seen, "the scanner was not told")
        scanner.checkReview()
        XCTAssertNil(scanner.problem)
        XCTAssertFalse(app.router.removals.entries.isEmpty)
        scanner.connect(try XCTUnwrap(scanner.review?.id))
        try app.turn()
        XCTAssertEqual(app.main.starts, 1)
        app.main.connect("again")
        XCTAssertTrue(app.router.removals.entries.isEmpty)
        app.router.foreground()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(tries, 2)
        XCTAssertEqual(app.router.pairingID(for: app.main.key.hex), "again")
    }

    @MainActor
    func testScanOfEnrollmentOwnedSlotCannotCancelOrTakeItOver() async throws {
        let app = try ScanInstallation()
        let scanner = PairingScanner(now: { 100 })
        let review = try app.review(scanner, key: app.extra.key)
        app.main.duringAuthorization = { intent in
            scanner.connect(review)
            XCTAssertEqual(scanner.problem, .alreadyPaired)
            XCTAssertFalse(intent.cancelled)
        }
        app.start()
        try await app.fire()
        XCTAssertNil(app.gate.active)
        XCTAssertEqual(app.extra.owner?.pairing, "inherited")
        XCTAssertEqual(app.extra.starts, 0)
        XCTAssertEqual(app.approvals, 0)
        XCTAssertTrue(app.turns.isEmpty)
        XCTAssertEqual(app.store.currentID, app.main.key.hex)
    }
}
