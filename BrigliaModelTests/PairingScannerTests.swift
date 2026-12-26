import BrigliaLink
import XCTest

/// A host with independently driven ticket, report and completion. No
/// payload is recorded by the fake. All time and handoffs are manual.
private final class ScannerHost: AssistantLink {
    let key: LinkPublicKey
    let gate: ScannerConsent
    var onChange: (() -> Void)?
    var stateKnown = true
    var device: String?
    var archived = false
    var wipe: Int64 = 0
    var pairing: PairingWait?
    var pairingRemoved: String?
    var notice: String?
    var ticket: PairingTicket?
    var reply: ((PairingProblem?) -> Void)?
    var draft = ComposerState()
    var requests = 0
    var cancellations = 0
    var reads = 0
    var report: AssistantDesk.Report?
    var foregrounds = 0
    var backgrounds = 0
    var owner: AssistantLinkRouter.Target?

    init(_ number: UInt8, _ gate: ScannerConsent) throws {
        self.gate = gate
        key = try LinkSecretKey(bytes: Array(repeating: 0, count: 31) + [number]).publicKey
    }

    var endpoint: AssistantLinkRouter.Endpoint {
        .init(link: self, foreground: { self.foregrounds += 1 }, background: { self.backgrounds += 1 },
              activeOwner: { self.owner = $0 })
    }

    var assistants: [Assistant] {
        guard device != nil || archived else { return [] }
        return [Assistant(id: key.hex, name: "Same", computer: "", version: "",
                          state: device == nil ? .disconnected : .idle, unread: 0, preview: "", accent: .sage)]
    }

    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) {
        let issued = PairingTicket()
        guard gate.bind(code, ticket: issued, cancel: { [weak self] in
            issued.revoke()
            if self?.ticket === issued { self?.cancelPairing() }
        }) else { completion(.withdrawn); return }
        requests += 1
        ticket = issued
        reply = completion
        pairing = PairingWait(name: "Same", expires: Date(timeIntervalSince1970: 200))
        onChange?()
    }

    func accept(_ phone: String = "fresh") {
        ticket?.made(phone)
        reply?(nil)
    }

    func show(_ phone: String = "fresh") {
        device = phone
        pairing = nil
        onChange?()
    }

    func cancelPairing() {
        cancellations += 1
        ticket?.revoke()
        pairing = nil
        onChange?()
    }

    func pairingID(for id: String) -> String? { id == key.hex ? device : nil }
    func chatID(for id: String) -> String? {
        device.map { ChatFront.identity(.init(assistant: id, device: $0, wipe: wipe)) }
    }
    func assistantOperations(for id: String) -> AssistantDesk.Report? { report }
    func composerGeneration(for id: String) -> Int { 0 }
    func dismissPairingRemoved() { pairingRemoved = nil }
    func dismissNotice() { notice = nil }
    func messages(for id: String) -> [ChatMessage] {
        [ChatMessage(.user, at: .distantPast, "kept")]
    }
    func markRead(assistantID: String) { reads += 1; onChange?() }
    func composer(for id: String) -> ComposerState { draft }
    func compose(_ text: String, for id: String) { draft.text = text; onChange?() }
    func record(_ on: Bool, for id: String) { draft.recording = on; onChange?() }
    func forget(assistantID: String, pairing: String?) { XCTFail() }
    func deleteChat(assistantID: String) { XCTFail() }
    func setFullQuality(_ on: Bool, for id: String) {}
    func attach(_ file: PickedFile, for id: String) {}
    func detach(_ fileID: UUID, for id: String) {}
    func sendComposed(to id: String, compressTooLarge: Bool) { XCTFail() }
    func sendRecording(_ audio: PickedFile?, to id: String, compressTooLarge: Bool, voiceOnly: Bool) { XCTFail() }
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
    func remote(for id: String) -> RemoteView? { nil }
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? { nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? { nil }
    func refreshRemote(assistantID: String) { XCTFail() }
    func hostPicker(open: Bool, assistantID: String) {}
    func hostRetry(assistantID: String) {}
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? { nil }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { nil }
}

private final class ScannerWorld {
    let gate = ScannerConsent()
    let old: ScannerHost
    let new: ScannerHost
    let extra: ScannerHost
    var now: Int64 = 100
    var slots: [LinkSlot] = [.legacy]
    var opens = 0
    var checks = 0
    var reservations = 0
    var approvals = 0
    var failReserve = false
    var turns: [@MainActor () -> Void] = []

    init() throws {
        old = try ScannerHost(1, gate)
        new = try ScannerHost(2, gate)
        extra = try ScannerHost(3, gate)
        old.device = "original"
    }

    @MainActor
    func install(consent: ((PairingOffer) -> Bool)? = nil) -> AppStore {
        let factory = AssistantLinkRouter.Factory(slots: { self.slots }, open: { slot in
            self.opens += 1
            if slot == .legacy { return self.old.endpoint }
            return slot.assistant == self.extra.key ? self.extra.endpoint : self.new.endpoint
        }, association: { key in
            self.checks += 1
            if key == self.old.key { return .legacy }
            return self.slots.contains(.additional(key)) ? .additional(key) : nil
        }, reserve: { key in
            if self.failReserve { throw LinkSlotFactory.Failure.unavailable }
            self.reservations += 1
            self.slots.append(.additional(key))
            return .additional(key)
        })
        let router = AssistantLinkRouter(factory: factory, now: { self.now }, consent: { offer in
            self.approvals += 1
            return consent?(offer) ?? self.gate.consume(offer)
        }, schedule: { work in
            self.gate.schedule(work) { self.turns.append($0) }
        })
        router.observeActiveOwners()
        return AppStore(link: router, isLive: true, scannerConsent: gate)
    }

    func scanner(_ store: AppStore) -> PairingScanner {
        let scanner = PairingScanner(now: { self.now })
        scanner.open(store)
        return scanner
    }

    @MainActor func advance() {
        let work = turns
        turns = []
        for turn in work { turn() }
    }

    func offer(_ host: ScannerHost? = nil, secret: UInt8 = 1, name: String = "Same",
               relay: String = "wss://relay.example", expires: Int64 = 200) throws -> PairingOffer {
        try PairingOffer(assistant: (host ?? new).key, relays: [relay],
                         secret: Array(repeating: secret, count: 16), name: name, expiresAt: expires)
    }

    @discardableResult
    func submit(_ scanner: PairingScanner, host: ScannerHost? = nil) throws -> UUID {
        scanner.read(try offer(host).payload(), input: scanner.input, camera: false)
        let id = try XCTUnwrap(scanner.review?.id)
        scanner.connect(id)
        return id
    }
}

final class PairingScannerTests: XCTestCase {
    @MainActor
    func testExistingInstallAndPassiveExtraStayQuietAcrossLifecycle() async throws {
        let world = try ScannerWorld()
        let store = world.install()
        let router = try XCTUnwrap(store.scannerRouter)
        let first = try XCTUnwrap(store.target)
        XCTAssertEqual(first.pairing, "original")
        XCTAssertTrue(store.canOpenScanner)
        XCTAssertTrue(store.pairedComputers.isEmpty)
        router.background()
        world.slots.append(.additional(world.extra.key))
        world.extra.device = "inherited"
        router.foreground()
        router.background()
        router.foreground()
        XCTAssertEqual(world.opens, 2)
        XCTAssertEqual(world.old.foregrounds, 2)
        XCTAssertEqual(world.extra.backgrounds, 1)
        XCTAssertEqual(world.extra.owner?.pairing, "inherited")
        XCTAssertEqual(store.target, first)
        XCTAssertEqual(world.approvals, 0)
        XCTAssertNil(world.gate.active)
        XCTAssertTrue(store.selectChat(store.captureChat(world.extra.key.hex)))
        world.old.stateKnown = false
        world.old.onChange?()
        XCTAssertFalse(store.canOpenScanner)
        XCTAssertEqual(store.currentID, world.extra.key.hex)
        store.composerText = "independent"
        XCTAssertEqual(world.extra.draft.text, "independent")
        world.old.stateKnown = true
        world.old.onChange?()
        store.isRecording = true
        XCTAssertFalse(store.canOpenScanner)
        store.isRecording = false
        XCTAssertTrue(store.canOpenScanner)
        XCTAssertEqual(world.old.requests + world.extra.requests, 0)
    }

    @MainActor
    func testCameraIsLocalUntilConfirmedAndDuplicateFramesAndClosedDoorsAreInert() async throws {
        let world = try ScannerWorld()
        let store = world.install()
        let scanner = world.scanner(store)
        let intent = store.selection
        let input = scanner.input
        scanner.read(try world.offer(name: "  A\n\u{202e}B\u{0}  ").payload(), input: input, camera: true)
        let first = try XCTUnwrap(scanner.review)
        XCTAssertEqual(first.name, "A B")
        scanner.read(try world.offer(secret: 2).payload(), input: input, camera: true)
        XCTAssertEqual(scanner.review, first)
        XCTAssertTrue(store.pairedComputers.isEmpty)
        XCTAssertEqual(store.selection, intent)
        scanner.withdraw()
        scanner.connect(first.id)
        scanner.read(try world.offer().payload(), input: input, camera: true)
        XCTAssertNil(scanner.review)
        let second = scanner.input
        scanner.read(try world.offer().payload(), input: second, camera: true)
        let id = try XCTUnwrap(scanner.review?.id)
        scanner.close()
        scanner.connect(id)
        scanner.open(store)
        scanner.read(try world.offer().payload(), input: second, camera: true)
        scanner.connect(id)
        world.advance()
        XCTAssertNil(scanner.review)
        XCTAssertEqual(world.approvals + world.checks + world.reservations + world.new.requests, 0)
        XCTAssertEqual(world.opens, 1)
        XCTAssertNil(world.new.owner)
        XCTAssertEqual(store.selection, intent)
    }

    @MainActor
    func testOnlyLatestConfirmedCameraRequestCanRunOnDelayedTurn() async throws {
        let world = try ScannerWorld()
        let store = world.install()
        let scanner = world.scanner(store)
        let initial = scanner.input
        scanner.read(try world.offer(world.extra).payload(), input: initial, camera: true)
        let retired = try XCTUnwrap(scanner.review?.id)
        scanner.connect(retired)
        store.cancelPairing()
        scanner.read(try world.offer().payload(), input: scanner.input, camera: true)
        let current = try XCTUnwrap(scanner.review?.id)
        scanner.read(try world.offer(world.extra).payload(), input: initial, camera: true)
        scanner.connect(retired)
        scanner.connect(current)
        scanner.connect(current)
        world.advance()
        XCTAssertEqual(world.reservations, 1)
        XCTAssertEqual(world.extra.requests, 0)
        XCTAssertEqual(world.new.requests, 1)
        world.new.accept()
        world.new.show()
        XCTAssertTrue(scanner.finish(try XCTUnwrap(scanner.ready)))
        XCTAssertEqual(store.target?.assistant, world.new.key.hex)
        XCTAssertFalse(scanner.door.isOpen)
        XCTAssertNil(world.gate.active)
    }

    @MainActor
    func testTypedReplacementInvalidatesButtonEvenForSamePublicFields() async throws {
        let world = try ScannerWorld()
        let store = world.install()
        let scanner = world.scanner(store)
        var clears = 0
        scanner.clearField = { clears += 1 }
        scanner.read("hello", input: scanner.input, camera: false)
        scanner.checkInput(scanner.input)
        XCTAssertEqual(scanner.problem, .notACode)
        scanner.read(try world.offer().payload(), input: scanner.input, camera: false)
        XCTAssertNil(scanner.problem)
        let first = try XCTUnwrap(scanner.review?.id)
        scanner.read(try world.offer(secret: 2).payload(), input: scanner.input, camera: false)
        let second = try XCTUnwrap(scanner.review?.id)
        scanner.connect(first)
        XCTAssertEqual(world.approvals, 0)
        scanner.connect(second)
        scanner.connect(second)
        XCTAssertEqual(clears, 1)
        XCTAssertEqual(world.approvals, 1)
        XCTAssertFalse(world.gate.consume(try world.offer(secret: 2)))
        world.advance()
        XCTAssertEqual(world.new.requests, 1)
        XCTAssertFalse(world.gate.bind(try world.offer(secret: 2).payload(), ticket: PairingTicket(), cancel: {}))
        scanner.withdraw()
        XCTAssertEqual(world.new.cancellations, 1)
    }

    @MainActor
    func testSupersededPresentationCannotReserveHandOffOrSelect() async throws {
        for stage in 0...2 {
            let world = try ScannerWorld()
            let store = world.install()
            let scanner = world.scanner(store)
            var presented = true
            scanner.open(store, isCurrent: { presented })
            world.new.stateKnown = stage != 1
            try world.submit(scanner)
            if stage > 0 { world.advance() }
            if stage == 2 {
                world.new.accept()
                world.new.show()
            }
            presented = false
            if let row = scanner.ready { XCTAssertFalse(scanner.finish(row)) }
            world.advance()
            world.new.stateKnown = true
            world.new.onChange?()
            XCTAssertEqual(world.reservations, stage == 0 ? 0 : 1)
            XCTAssertEqual(world.new.requests, stage == 2 ? 1 : 0)
            XCTAssertNil(world.gate.active)
            XCTAssertEqual(store.currentID, world.old.key.hex)
            XCTAssertEqual(world.new.reads, 0)
        }
    }

    @MainActor
    func testBadRelayAndUnmatchedHandoffFailClosedAndAllowFreshReview() async throws {
        let world = try ScannerWorld()
        let store = world.install()
        let scanner = world.scanner(store)
        scanner.read(try world.offer(relay: "ws://relay.example").payload(), input: scanner.input, camera: true)
        XCTAssertEqual(scanner.problem, .relay)
        XCTAssertNil(scanner.review)
        XCTAssertEqual(world.approvals, 0)
        try world.submit(scanner)
        let selection = store.selection
        store.pair(code: try world.offer().payload()) { XCTAssertEqual($0, .withdrawn) }
        XCTAssertEqual(selection, store.selection)
        XCTAssertFalse(world.gate.bind(try world.offer(secret: 2).payload(), ticket: PairingTicket(), cancel: {}))
        world.advance()
        XCTAssertEqual(world.new.requests, 0)
        XCTAssertEqual(scanner.problem, .withdrawn)
        XCTAssertNil(world.gate.active)
        try world.submit(scanner)
        world.advance()
        XCTAssertEqual(world.new.requests, 1)
        world.new.reply?(nil) // A callback with no accepted device.
        XCTAssertEqual(scanner.problem, .withdrawn)
        world.new.show()
        XCTAssertNil(scanner.ready)
        XCTAssertEqual(store.currentID, world.old.key.hex)
    }

    @MainActor
    func testUnmatchedOfferBurnsAdmissionAndDirectAndDelayedAttemptsAreDenied() async throws {
        for field in 0..<5 {
            let world = try ScannerWorld()
            let mismatch: PairingOffer
            switch field {
            case 0: mismatch = try world.offer(world.extra)
            case 1: mismatch = try world.offer(secret: 2)
            case 2: mismatch = try world.offer(name: "Other")
            case 3: mismatch = try world.offer(relay: "wss://another.example")
            default: mismatch = try world.offer(expires: 201)
            }
            let store = world.install { offer in
                XCTAssertFalse(world.gate.consume(mismatch))
                return world.gate.consume(offer)
            }
            let scanner = world.scanner(store)
            try world.submit(scanner)
            XCTAssertEqual(scanner.problem, .withdrawn)
            XCTAssertFalse(scanner.asking)
            XCTAssertFalse(world.gate.consume(try world.offer()))
            store.scannerRouter?.pair(code: try world.offer().payload()) { XCTAssertEqual($0, .withdrawn) }
            world.advance()
            XCTAssertEqual(world.checks + world.reservations + world.new.requests, 0)
            XCTAssertEqual(store.currentID, world.old.key.hex)
        }
    }

    @MainActor
    func testExpiryBeforeConnectBeforeReservationAndBeforeFirstReport() async throws {
        for stage in 0...3 {
            let world = try ScannerWorld()
            let store = world.install()
            let scanner = world.scanner(store)
            world.new.stateKnown = false
            scanner.read(try world.offer(expires: 100).payload(), input: scanner.input, camera: true)
            XCTAssertEqual(scanner.problem, .expired)
            XCTAssertNil(scanner.review)
            scanner.read(try world.offer().payload(), input: scanner.input, camera: true)
            let id = try XCTUnwrap(scanner.review?.id)
            if stage > 0 { scanner.connect(id) }
            if stage > 1 { world.advance() }
            world.now = 200
            if stage == 0 { scanner.connect(id) }
            if stage == 1 { world.advance() }
            if stage == 2 { scanner.expireIfNeeded() }
            world.new.stateKnown = true
            world.new.onChange?()
            XCTAssertEqual(scanner.problem, .expired)
            XCTAssertNil(scanner.review)
            XCTAssertNil(world.gate.active)
            XCTAssertEqual(world.new.requests, 0)
            XCTAssertEqual(world.reservations, stage > 1 ? 1 : 0)
            XCTAssertEqual(store.currentID, world.old.key.hex)
        }
    }

    @MainActor
    func testCloseBeforeAndAfterReservationAndWhileWaitingForAcceptance() async throws {
        for stage in 0...3 {
            let world = try ScannerWorld()
            let store = world.install()
            let scanner = world.scanner(store)
            world.new.stateKnown = stage != 1
            try world.submit(scanner)
            if stage > 0 { world.advance() }
            if stage == 3 { world.new.accept() }
            scanner.close()
            store.scannerRouter?.background()
            world.advance()
            world.new.stateKnown = true
            world.new.onChange?()
            store.scannerRouter?.foreground()
            world.new.accept()
            world.new.show()
            XCTAssertNil(scanner.ready)
            XCTAssertNil(scanner.review)
            XCTAssertFalse(scanner.asking)
            XCTAssertEqual(world.new.requests, stage < 2 ? 0 : 1)
            XCTAssertEqual(world.new.cancellations, stage < 2 ? 0 : 1)
            XCTAssertEqual(store.currentID, world.old.key.hex)
            XCTAssertEqual(world.new.reads, 0)
            XCTAssertEqual(world.old.cancellations, 0)
        }
    }

    @MainActor
    func testNewComputerFromSameNamedChatRequiresExactReportAndAcceptanceInEitherOrder() async throws {
        for earlyReport in [false, true] {
            let world = try ScannerWorld()
            let store = world.install()
            let old = try XCTUnwrap(store.target)
            store.composerText = "draft"
            let scanner = world.scanner(store)
            world.new.stateKnown = false
            try world.submit(scanner)
            world.advance()
            XCTAssertEqual(world.new.requests, 0)
            world.old.onChange?()
            XCTAssertNil(scanner.ready)
            world.new.stateKnown = true
            world.new.onChange?()
            XCTAssertEqual(world.new.requests, 1)
            XCTAssertNil(world.new.owner)
            if earlyReport { world.new.show() } else { world.new.accept() }
            XCTAssertNil(scanner.ready)
            XCTAssertEqual(store.target, old)
            world.old.onChange?()
            if earlyReport { world.new.accept() } else { world.new.show() }
            let target = try XCTUnwrap(scanner.ready)
            XCTAssertEqual(target.pairing, "fresh")
            XCTAssertEqual(target.assistant, world.new.key.hex)
            XCTAssertFalse(scanner.finish(old))
            XCTAssertTrue(scanner.finish(target))
            XCTAssertFalse(scanner.finish(target))
            XCTAssertEqual(store.target, target)
            XCTAssertEqual(world.new.reads, 1)
            XCTAssertEqual(world.new.cancellations, 0)
            XCTAssertEqual(world.approvals, 1)
            XCTAssertTrue(store.selectChat(old))
            XCTAssertEqual(store.composerText, "draft")
            world.new.accept()
            XCTAssertEqual(store.target, old)
        }
    }

    @MainActor
    func testAlreadyPairedAndUnrelatedPendingLinksNeverGetConsentOrCancellation() async throws {
        let world = try ScannerWorld()
        let store = world.install()
        let scanner = world.scanner(store)
        scanner.read(try world.offer(world.old).payload(), input: scanner.input, camera: true)
        XCTAssertNil(scanner.review)
        XCTAssertEqual(scanner.problem, .alreadyPaired)
        scanner.read(try world.offer().payload(), input: scanner.input, camera: true)
        let review = try XCTUnwrap(scanner.review)
        world.old.pairing = PairingWait(name: "Same", expires: Date(timeIntervalSince1970: 200))
        world.old.onChange?()
        XCTAssertFalse(store.canOpenScanner)
        scanner.connect(review.id)
        scanner.read(try world.offer().payload(), input: scanner.input, camera: true)
        XCTAssertNil(scanner.review)
        scanner.close()
        XCTAssertEqual(world.approvals, 0)
        XCTAssertEqual(world.old.cancellations, 0)
        XCTAssertNotNil(store.pairing)
        XCTAssertEqual(store.currentID, world.old.key.hex)
    }

    @MainActor
    func testForeignDeviceReplacementWipeLostWaitAndManualSelectionInvalidateFocus() async throws {
        for mode in ["foreign", "replaced", "wipe", "lost", "selected", "expired"] {
            let world = try ScannerWorld()
            let store = world.install()
            let scanner = world.scanner(store)
            try world.submit(scanner)
            world.advance()
            world.new.accept()
            if mode == "lost" {
                world.new.pairing = nil
                world.new.onChange?()
            } else if mode == "selected" {
                XCTAssertTrue(store.selectChat(store.target))
            } else if mode == "foreign" {
                world.new.show("different")
            } else {
                world.new.show()
                let result = try XCTUnwrap(scanner.ready)
                if mode == "expired" { world.now = 200 }
                if mode == "replaced" { world.new.device = "other" }
                if mode == "wipe" { world.new.wipe += 1 }
                world.new.onChange?()
                XCTAssertFalse(scanner.finish(result), mode)
            }
            world.new.show()
            XCTAssertNil(scanner.ready, mode)
            XCTAssertEqual(store.currentID, world.old.key.hex, mode)
            XCTAssertEqual(world.new.reads, 0, mode)
        }
    }

    @MainActor
    func testRefusalAndRemovalCanRetryWithoutReusingAnOldCompletion() async throws {
        let world = try ScannerWorld()
        let store = world.install()
        let scanner = world.scanner(store)
        world.failReserve = true
        try world.submit(scanner)
        world.advance()
        XCTAssertEqual(scanner.problem, .storage)
        world.failReserve = false
        store.scannerRouter?.recover()
        try world.submit(scanner)
        world.advance()
        let stale = try XCTUnwrap(world.new.reply)
        stale(.storage)
        XCTAssertFalse(scanner.asking)
        XCTAssertEqual(scanner.problem, .storage)
        try world.submit(scanner)
        world.advance()
        stale(nil)
        XCTAssertNil(scanner.ready)
        world.new.accept()
        world.new.pairingRemoved = "removed"
        world.new.pairing = nil
        world.new.onChange?()
        XCTAssertNil(scanner.problem)
        XCTAssertFalse(scanner.asking)
        XCTAssertEqual(store.pairingRemoved, "removed")
        try world.submit(scanner)
        world.advance()
        world.new.accept()
        world.new.show()
        XCTAssertTrue(scanner.finish(try XCTUnwrap(scanner.ready)))
        XCTAssertEqual(world.new.reads, 1)
        XCTAssertEqual(world.reservations, 1)
    }

    @MainActor
    func testFreshInstallAndReconnectingAnArchivedLegacyChat() async throws {
        for archived in [false, true] {
            let world = try ScannerWorld()
            world.old.device = nil
            world.old.archived = archived
            let store = world.install()
            XCTAssertEqual(store.isPaired, archived)
            if archived { XCTAssertEqual(store.messages.count, 1) }
            let scanner = world.scanner(store)
            let host = archived ? world.old : world.new
            try world.submit(scanner, host: host)
            world.advance()
            host.accept()
            host.show()
            XCTAssertTrue(scanner.finish(try XCTUnwrap(scanner.ready)))
            XCTAssertEqual(store.target?.assistant, host.key.hex)
            XCTAssertEqual(world.reservations, archived ? 0 : 1)
            XCTAssertEqual(store.messages.count, 1)
            XCTAssertEqual(world.approvals, 1)
        }
    }

    @MainActor
    func testOnlyMatchingAuthenticatedDirectorySuppliesComputerAndRoster() async throws {
        let world = try ScannerWorld()
        world.extra.device = "extra"
        world.slots.append(.additional(world.extra.key))
        let store = world.install()
        let main = try AssistantIdentity(id: "default", generation: "one", key: world.old.key)
        let other = try AssistantIdentity(id: "work", generation: "two", key: world.extra.key)
        let directory = try ComputerDirectory(computer: world.old.key, revision: 1, name: "Desktop", reason: nil,
            entries: [.init(identity: main, character: .bree, name: "Same", state: .free),
                      .init(identity: other, character: .ginger, name: "Work", state: .working)])
        var desk = AssistantDesk()
        let scope = ChatScope(assistant: world.old.key.hex, device: "original", wipe: 0)
        desk.restore(AssistantJournal(owner: .init(scope: scope, pairing: 1)))
        desk.refresh()
        var report = desk.report
        report.directory = directory
        world.old.report = report
        world.old.onChange?()
        let computer = try XCTUnwrap(store.pairedComputers.first)
        XCTAssertEqual(computer.name, "Desktop")
        XCTAssertEqual(computer.members.map(\.name), ["Same", "Work"])
        XCTAssertEqual(computer.members.last?.target, store.captureChat(world.extra.key.hex))
        world.old.show("replacement")
        XCTAssertTrue(store.pairedComputers.isEmpty)
        XCTAssertEqual(world.approvals, 0)
        XCTAssertEqual(world.extra.requests, 0)
    }
}
