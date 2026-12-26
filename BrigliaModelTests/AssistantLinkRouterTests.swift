import BrigliaLink
import XCTest

private let rowID = UUID(uuidString: "00000000-0000-0000-0000-000000000123")!
private let instant = Date(timeIntervalSince1970: 100)
private let option = ProviderOption(id: "provider", kind: .openRouter, name: "Provider", detail: "")

/// No host, file system, defaults, timers, sockets or app lifecycle. Even
/// completions and the turn before a pairing handoff are driven by hand.
private final class ManualLink: AssistantLink {
    var onChange: (() -> Void)?
    var stateKnown = true
    var assistants: [Assistant] = []
    var devices: [String: String] = [:]
    var wipes: [String: Int] = [:]
    var generations: [String: Int] = [:]
    var history: [String: [ChatMessage]] = [:]
    var drafts: [String: ComposerState] = [:]
    var reads: [String] = []
    var retries: [(String, UUID)] = []
    var recordings: [(String, PickedFile?)] = []
    var sent: [String] = []
    var changes: [RouteChange.Change] = []
    var saved = AssistantSettings()
    var view = RemoteView()
    var answers: [(ProviderCheck) -> Void] = []
    var notice: String?
    var pairingRemoved: String?
    var pairing: PairingWait?
    var pairRequests: [String] = []
    var pairAnswer: ((PairingProblem?) -> Void)?
    var cancellations = 0
    var foregrounds = 0
    var backgrounds = 0

    func show(_ key: LinkPublicKey, computer: String, device: String? = "phone") {
        let id = key.hex
        assistants.removeAll { $0.id == id }
        assistants.append(Assistant(id: id, name: "Bree", computer: computer, version: "",
                                    state: device == nil ? .disconnected : .idle, unread: 1,
                                    preview: "", accent: .chestnut))
        devices[id] = device
        history[id] = [ChatMessage(id: rowID, .user, at: instant, computer, delivery: .waiting)]
        onChange?()
    }

    func restore(from previous: ManualLink) {
        assistants = previous.assistants
        devices = previous.devices
        wipes = previous.wipes
        history = previous.history
    }

    func pairingID(for id: String) -> String? { devices[id] }
    func chatID(for id: String) -> String? {
        devices[id].map { id + ":" + $0 + ":" + String(wipes[id] ?? 0) }
    }
    func composerGeneration(for id: String) -> Int { generations[id] ?? 0 }
    func messages(for id: String) -> [ChatMessage] { history[id] ?? [] }
    func composer(for id: String) -> ComposerState { drafts[id] ?? ComposerState() }
    func compose(_ text: String, for id: String) { drafts[id, default: ComposerState()].text = text }
    func record(_ on: Bool, for id: String) { drafts[id, default: ComposerState()].recording = on }
    func attach(_ file: PickedFile, for id: String) { drafts[id, default: ComposerState()].files.append(ComposerFile(picked: file)) }
    func detach(_ fileID: UUID, for id: String) { drafts[id]?.files.removeAll { $0.id == fileID } }
    func setFullQuality(_ on: Bool, for id: String) { drafts[id, default: ComposerState()].fullQuality = on }
    func sendComposed(to id: String, compressTooLarge: Bool) { sent.append(id); drafts[id] = nil }
    func sendRecording(_ audio: PickedFile?, to id: String, compressTooLarge: Bool, voiceOnly: Bool) {
        recordings.append((id, audio))
        record(false, for: id)
    }
    func send(_ draft: Draft, to id: String) { sent.append(id) }
    func retry(_ messageID: UUID, assistantID: String) { retries.append((assistantID, messageID)) }
    func choose(_ choice: Choice, in messageID: UUID, assistantID: String) {}
    func markRead(assistantID: String) { reads.append(assistantID) }
    func stop(assistantID: String) {}
    func perform(_ action: AssistantAction, assistantID: String) {}
    func rename(assistantID: String, to name: String) {}
    func status(for id: String) -> StatusSnapshot { StatusSnapshot(pendingChanges: view.waitingSettings) }
    func settings(for id: String) -> AssistantSettings { saved }
    func update(_ settings: AssistantSettings, assistantID: String) { saved = settings }
    func providers(for id: String) -> [ProviderOption] { [option] }
    func models(for id: String, providerID: String) -> [ModelOption] { [] }
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { [] }
    func relays(for id: String) -> [Relay] { [] }
    func remote(for id: String) -> RemoteView? { view }
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? { rowID }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { changes.append(change); return rowID }
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? {
        changeRoute(change, assistantID: assistantID)
    }
    func refreshRemote(assistantID: String) {}
    func hostPicker(open: Bool, assistantID: String) {}
    func hostRetry(assistantID: String) {}
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? { rowID }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? {
        view.presses.append(.init(id: rowID, ask: .provider(ask), at: instant, outcome: .waiting))
        return rowID
    }
    func addProvider(_ request: ProviderRequest, assistantID: String, completion: @escaping (ProviderCheck) -> Void) {
        answers.append(completion)
    }
    func removeProvider(_ providerID: String, assistantID: String) {}
    func chatGPTSignInURL(assistantID: String) -> URL { URL(string: "about:blank")! }
    func finishChatGPTSignIn(assistantID: String, completion: @escaping (ProviderCheck) -> Void) {
        answers.append(completion)
    }
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) {
        guard let offer = try? PairingOffer(payload: code) else { XCTFail("Unvalidated code"); return }
        pairRequests.append(offer.assistant.hex)
        pairAnswer = completion
        pairing = PairingWait(name: offer.name, expires: Date(timeIntervalSince1970: Double(offer.expiresAt)))
        onChange?()
    }
    func cancelPairing() { cancellations += 1; pairing = nil; onChange?() }
    func dismissPairingRemoved() { pairingRemoved = nil; onChange?() }
    func dismissNotice() { notice = nil; onChange?() }
    func forget(assistantID id: String, pairing: String?) {
        devices[id] = nil
        drafts[id] = nil
        if let index = assistants.firstIndex(where: { $0.id == id }) { assistants[index].state = .disconnected }
        onChange?()
    }
    func deleteChat(assistantID id: String) {
        generations[id, default: 0] += 1
        drafts[id] = nil
        history[id] = nil
        assistants.removeAll { $0.id == id && $0.state.isDisconnected }
        onChange?()
    }
}

private final class ManualSlots {
    let legacy = ManualLink()
    var slots: [LinkSlot] = [.legacy]
    var extra: [LinkPublicKey: ManualLink] = [:]
    var broken: Set<LinkSlot> = []
    var damagedCatalog = false
    var refuseVerification = false
    var pendingLegacy: LinkPublicKey?
    var delayedStart = false
    var failAfterReserve = false
    var refusesForgetting = false
    var forgotten: [LinkSlot] = []
    var reservations: [LinkPublicKey] = []
    var opens: [LinkSlot: Int] = [:]
    var seconds: Int64 = 100
    var turns: [@MainActor () -> Void] = []

    @discardableResult
    func install(_ key: LinkPublicKey) -> ManualLink {
        let link = ManualLink()
        extra[key] = link
        slots.append(.additional(key))
        return link
    }

    var factory: AssistantLinkRouter.Factory {
        .init(slots: { [self] in
            if damagedCatalog { throw LinkSlotFactory.Failure.invalidCatalog }
            return slots
        }, open: { [self] slot in
            opens[slot, default: 0] += 1
            guard !broken.contains(slot) else { throw LinkSlotFactory.Failure.unavailable }
            let child: ManualLink
            switch slot {
            case .legacy: child = legacy
            case .additional(let key): child = try XCTUnwrap(extra[key])
            }
            return .init(link: child, foreground: { child.foregrounds += 1 }, background: { child.backgrounds += 1 })
        }, association: { [self] key in
            if refuseVerification { throw LinkSlotFactory.Failure.inconsistentSlot }
            if pendingLegacy == key || legacy.assistants.contains(where: { $0.id == key.hex }) { return .legacy }
            return extra[key] == nil ? nil : .additional(key)
        }, reserve: { [self] key in
            XCTAssertNil(extra[key])
            reservations.append(key)
            install(key).stateKnown = !delayedStart
            if failAfterReserve { throw LinkSlotFactory.Failure.unavailable }
            return .additional(key)
        }, close: { _ in true }, forget: { [self] slot in
            if refusesForgetting { throw LinkSlotFactory.Failure.unavailable }
            forgotten.append(slot)
            slots.removeAll { $0 == slot }
            if let key = slot.assistant { extra[key] = nil }
        })
    }

    @MainActor func router() -> AssistantLinkRouter {
        AssistantLinkRouter(factory: factory, now: { self.seconds }, consent: { _ in true },
                            schedule: { self.turns.append($0) })
    }

    @MainActor func advance() {
        let work = turns
        turns = []
        for turn in work { turn() }
    }

    func restart() -> ManualSlots {
        let next = ManualSlots()
        next.legacy.restore(from: legacy)
        for slot in slots {
            if let key = slot.assistant, let previous = extra[key] {
                next.install(key).restore(from: previous)
            }
        }
        return next
    }
}

final class AssistantLinkRouterTests: XCTestCase {
    private func key(_ n: Int) throws -> LinkPublicKey {
        try LinkSecretKey(bytes: Array(repeating: 0, count: 31) + [UInt8(n)]).publicKey
    }

    private func code(_ key: LinkPublicKey, expires: Int64 = 200, relay: String = "wss://relay.example") throws -> String {
        try PairingOffer(assistant: key, relays: [relay], secret: Array(repeating: 7, count: 16),
                         name: "Bree", expiresAt: expires).payload()
    }

    @MainActor
    func testTwoComputersSameNameAndRowIDKeepOriginalChatAndLateMedia() async throws {
        let a = try key(1), b = try key(2)
        let slots = ManualSlots()
        let one = slots.legacy, two = slots.install(b)
        one.show(a, computer: "One")
        two.show(b, computer: "Two")
        let router = slots.router()
        XCTAssertTrue(router.stateKnown)
        XCTAssertEqual(router.assistants.map(\.name), ["Bree", "Bree"])
        XCTAssertEqual(router.assistants.map(\.id), [a.hex, b.hex])
        XCTAssertEqual(router.chatID(for: a.hex), a.hex + ":phone:0")
        let target = try XCTUnwrap(router.capture(a.hex))
        router.compose("one", for: a.hex)
        router.record(true, for: a.hex)
        router.setFullQuality(true, for: a.hex)
        router.markRead(assistantID: b.hex)
        router.compose("two", for: b.hex)
        let file = PickedFile(id: rowID, data: Data([1]), name: "one.txt", mime: "text/plain", kind: .file)
        let voice = PickedFile(id: rowID, data: Data([2]), name: "one.m4a", mime: "audio/mp4", kind: .voice)
        await Task.yield()
        XCTAssertTrue(router.activeLink(for: target) === one)
        XCTAssertTrue(router.withTarget(target) { link, id in
            link.attach(file, for: id)
            link.sendRecording(voice, to: id, compressTooLarge: false, voiceOnly: true)
            link.retry(rowID, assistantID: id)
        })
        XCTAssertEqual(one.recordings.first?.0, a.hex)
        XCTAssertEqual(one.recordings.first?.1, voice)
        XCTAssertEqual(one.retries.first?.0, a.hex)
        XCTAssertEqual(one.retries.first?.1, rowID)
        XCTAssertTrue(two.retries.isEmpty)
        XCTAssertTrue(two.recordings.isEmpty)
        XCTAssertEqual(two.reads, [b.hex])
        XCTAssertTrue(one.reads.isEmpty)
        XCTAssertEqual(router.composer(for: a.hex).files.map(\.id), [rowID])
        XCTAssertTrue(router.composer(for: a.hex).fullQuality)
        XCTAssertEqual(router.composer(for: b.hex), ComposerState(text: "two"))
        one.history[a.hex]?[0].delivery = .seen
        one.onChange?()
        XCTAssertEqual(router.messages(for: a.hex).first?.delivery, .seen)
        XCTAssertEqual(router.messages(for: b.hex).first?.delivery, .waiting)
        router.sendComposed(to: b.hex, compressTooLarge: false)
        XCTAssertEqual(two.sent, [b.hex])
        XCTAssertEqual(router.composer(for: a.hex).text, "one")
        router.send(Draft(text: "unknown"), to: "Bree")
        router.retry(rowID, assistantID: "missing")
        XCTAssertTrue(one.sent.isEmpty)
        XCTAssertEqual(one.retries.count, 1)
        XCTAssertTrue(two.retries.isEmpty)
        XCTAssertTrue(router.messages(for: "unknown").isEmpty)
        XCTAssertNil(router.run(.prune, assistantID: "unknown"))
    }

    @MainActor
    func testProvidersStayWithOriginalPairingEvenForLateAnswersAndReusedRequestID() async throws {
        let a = try key(1), b = try key(2)
        let slots = ManualSlots()
        let one = slots.legacy, two = slots.install(b)
        one.show(a, computer: "One")
        two.show(b, computer: "Two")
        let router = slots.router()
        let target = try XCTUnwrap(router.capture(a.hex))
        var results: [ProviderCheck] = []
        router.addProvider(.init(kind: .openRouter), assistantID: a.hex) { results.append($0) }
        router.markRead(assistantID: b.hex)
        let ask = ProviderAsk(kind: .serverCheck(address: "https://server.example"))
        XCTAssertNil(router.provider(ask, secret: nil, assistantID: b.hex, chat: target.chat))
        XCTAssertEqual(router.provider(ask, secret: nil, assistantID: a.hex, chat: target.chat), rowID)
        XCTAssertEqual(router.provider(ask, secret: nil, assistantID: b.hex, chat: router.chatID(for: b.hex)), rowID)
        guard !one.view.presses.isEmpty else { return XCTFail("Missing press") }
        one.view.presses[0].outcome = .done(code: "ok", lines: nil)
        one.view.waitingSettings = ["Model"]
        one.onChange?()
        XCTAssertEqual(router.remote(for: a.hex)?.presses.first?.outcome, .done(code: "ok", lines: nil))
        XCTAssertEqual(router.remote(for: b.hex)?.presses.first?.outcome, .waiting)
        XCTAssertEqual(router.status(for: a.hex).pendingChanges, ["Model"])
        XCTAssertEqual(router.status(for: b.hex).pendingChanges, [])
        var settings = router.settings(for: a.hex)
        settings.modelID = "another"
        router.update(settings, assistantID: target.assistant)
        XCTAssertEqual(one.saved, settings)
        XCTAssertNotEqual(two.saved, settings)
        XCTAssertEqual(router.changeRoute(.model("another"), assistantID: a.hex, chat: target.chat), rowID)
        XCTAssertTrue(two.changes.isEmpty)
        one.answers.first?(.ok(option))
        XCTAssertEqual(results, [.ok(option)])
        router.finishChatGPTSignIn(assistantID: a.hex) { results.append($0) }
        one.show(a, computer: "One", device: "replacement")
        one.answers.last?(.ok(option))
        XCTAssertEqual(results.count, 2)
        guard case .failed? = results.last else { return XCTFail("Late sign-in accepted") }
        XCTAssertNil(router.activeLink(for: target))
        XCTAssertNil(router.changeRoute(.model("late"), assistantID: a.hex, chat: target.chat))
        XCTAssertNil(router.act(.stop, assistantID: a.hex, chat: target.chat))
        XCTAssertEqual(one.changes, [.model("another")])
        router.forget(assistantID: a.hex, pairing: target.pairing)
        router.forget(assistantID: a.hex, pairing: nil)
        XCTAssertEqual(router.pairingID(for: a.hex), "replacement")
        let beforeWipe = try XCTUnwrap(router.capture(a.hex))
        one.wipes[a.hex] = 1
        one.onChange?()
        XCTAssertNil(router.activeLink(for: beforeWipe))
        let beforeDelete = try XCTUnwrap(router.capture(a.hex))
        router.deleteChat(assistantID: a.hex)
        XCTAssertEqual(router.composerGeneration(for: a.hex), 1)
        XCTAssertEqual(router.composerGeneration(for: b.hex), 0)
        XCTAssertFalse(router.withTarget(beforeDelete) { _, _ in XCTFail("Stale recording") })
        one.assistants = []
        one.show(try key(3), computer: "One")
        XCTAssertNil(router.capture(a.hex))
        XCTAssertTrue(router.messages(for: a.hex).isEmpty)
        XCTAssertNotNil(router.capture(b.hex))
    }

    @MainActor
    func testInvalidExpiredUnapprovedAndCancelledOffersNeverReserve() async throws {
        let slots = ManualSlots()
        let b = try key(2)
        let offer = try code(b)
        let unapproved = AssistantLinkRouter(factory: slots.factory, now: { 100 })
        unapproved.pair(code: offer) { XCTAssertEqual($0, .withdrawn) }
        let other = ManualSlots()
        let router = other.router()
        var answers: [PairingProblem?] = []
        let finish: (PairingProblem?) -> Void = { answers.append($0) }
        router.pair(code: offer + "!", completion: finish)
        router.pair(code: try code(b, expires: 100), completion: finish)
        router.pair(code: try code(b, relay: "ws://relay.example"), completion: finish)
        router.pair(code: offer, completion: finish)
        router.cancelPairing()
        other.advance()
        router.pair(code: offer, completion: finish)
        other.seconds = 200
        other.advance()
        XCTAssertEqual(answers, [.notACode, .expired, .relay, .withdrawn, .expired])
        XCTAssertTrue(slots.reservations.isEmpty)
        XCTAssertTrue(other.reservations.isEmpty)
        XCTAssertTrue(other.legacy.pairRequests.isEmpty)
        XCTAssertEqual(other.opens, [.legacy: 1])
    }

    @MainActor
    func testFreshHostNeedsAReadableReportAndCancellationIsFinal() async throws {
        let b = try key(2)
        for outcome in ["ready", "unreadable", "cancelled", "expired"] {
            let slots = ManualSlots()
            slots.delayedStart = true
            let router = slots.router()
            var answers: [PairingProblem?] = []
            router.pair(code: try code(b)) { answers.append($0) }
            slots.advance()
            let child = try XCTUnwrap(slots.extra[b])
            XCTAssertFalse(router.stateKnown)
            XCTAssertTrue(child.pairRequests.isEmpty)
            XCTAssertTrue(answers.isEmpty)
            if outcome == "cancelled" { router.cancelPairing() }
            if outcome == "expired" { slots.seconds = 200 }
            child.stateKnown = outcome != "unreadable"
            child.onChange?()
            child.stateKnown = true
            child.onChange?()
            router.recover()
            if outcome == "ready" {
                XCTAssertEqual(child.pairRequests, [b.hex])
                child.pairAnswer?(nil)
                XCTAssertEqual(answers, [nil])
            } else {
                XCTAssertTrue(child.pairRequests.isEmpty)
                let expected: PairingProblem = outcome == "expired" ? .expired : outcome == "cancelled" ? .withdrawn : .storage
                XCTAssertEqual(answers, [expected])
            }
            XCTAssertEqual(slots.reservations, [b])
        }
    }

    @MainActor
    func testInterruptedLegacyRequestAndContradictoryCatalog() async throws {
        let key = try key(1)
        let slots = ManualSlots()
        slots.pendingLegacy = key
        let router = slots.router()
        router.pair(code: try code(key)) { XCTAssertNil($0) }
        slots.advance()
        XCTAssertEqual(slots.legacy.pairRequests, [key.hex])
        slots.legacy.pairAnswer?(nil)
        XCTAssertTrue(slots.reservations.isEmpty)

        let conflict = ManualSlots()
        conflict.pendingLegacy = key
        let second = conflict.install(key)
        let disputed = conflict.router()
        disputed.pair(code: try code(key)) { XCTAssertEqual($0, .storage) }
        conflict.advance()
        XCTAssertTrue(second.pairRequests.isEmpty)
        XCTAssertTrue(conflict.legacy.pairRequests.isEmpty)
        XCTAssertTrue(conflict.reservations.isEmpty)
    }

    @MainActor
    func testSecondComputerCancellationAndUnpairLeaveFirstAndItsDraftAlone() async throws {
        let slots = ManualSlots()
        let a = try key(1), b = try key(2)
        slots.legacy.show(a, computer: "One")
        let router = slots.router()
        router.compose("keep", for: a.hex)
        let target = try XCTUnwrap(router.capture(a.hex))
        var answers: [PairingProblem?] = []
        let finish: (PairingProblem?) -> Void = { answers.append($0) }
        router.pair(code: try code(a), completion: finish)
        slots.advance()
        XCTAssertEqual(answers, [.alreadyPaired])
        router.pair(code: try code(b), completion: finish)
        slots.advance()
        let second = try XCTUnwrap(slots.extra[b])
        XCTAssertEqual(slots.reservations, [b])
        XCTAssertEqual(second.pairRequests, [b.hex])
        XCTAssertEqual(router.pairing?.name, "Bree")
        let oldAnswer = try XCTUnwrap(second.pairAnswer)
        router.cancelPairing()
        XCTAssertEqual(second.cancellations, 1)
        XCTAssertEqual(slots.legacy.cancellations, 0)
        XCTAssertNil(router.pairing)
        router.pair(code: try code(b), completion: finish)
        slots.advance()
        oldAnswer(nil)
        XCTAssertEqual(answers, [.alreadyPaired, .withdrawn])
        second.pairAnswer?(nil)
        XCTAssertEqual(answers, [.alreadyPaired, .withdrawn, nil])
        XCTAssertNotNil(router.pairing)
        second.pairing = nil
        second.show(b, computer: "Two")
        XCTAssertNil(router.pairing)
        XCTAssertEqual(router.capture(a.hex), target)
        let paired = try XCTUnwrap(router.capture(b.hex))
        router.forget(assistantID: b.hex, pairing: paired.pairing)
        XCTAssertNil(router.capture(b.hex))
        XCTAssertEqual(router.messages(for: b.hex).first?.text, "Two")
        router.compose("no", for: b.hex)
        router.retry(rowID, assistantID: b.hex)
        router.send(Draft(text: "no"), to: b.hex)
        XCTAssertTrue(second.drafts.isEmpty)
        XCTAssertTrue(second.sent.isEmpty)
        XCTAssertTrue(second.retries.isEmpty)
        router.pair(code: try code(b), completion: finish)
        slots.advance()
        XCTAssertEqual(slots.reservations, [b])
        XCTAssertEqual(second.pairRequests.count, 3)
        second.pairAnswer?(nil)
        second.pairing = nil
        second.show(b, computer: "Two", device: "again")
        XCTAssertNil(router.activeLink(for: paired))
        XCTAssertEqual(router.composer(for: a.hex).text, "keep")
        XCTAssertEqual(router.capture(a.hex), target)
        XCTAssertEqual(slots.opens, [.legacy: 1, .additional(b): 1])
    }

    @MainActor
    func testLegacyArchivesStaySeparateAndCannotBeSplitAcrossWritableStores() async throws {
        let slots = ManualSlots()
        let a = try key(1), b = try key(2), c = try key(3)
        slots.legacy.show(a, computer: "One")
        slots.legacy.show(b, computer: "Two", device: nil)
        slots.legacy.show(c, computer: "Three", device: nil)
        let router = slots.router()
        XCTAssertEqual(router.assistants.map(\.id), [a.hex, b.hex, c.hex])
        router.markRead(assistantID: b.hex)
        XCTAssertEqual(slots.legacy.reads, [b.hex])
        XCTAssertEqual(router.messages(for: b.hex).first?.text, "Two")
        XCTAssertEqual(router.messages(for: c.hex).first?.text, "Three")
        var answers: [PairingProblem?] = []
        router.pair(code: try code(b)) { answers.append($0) }
        slots.advance()
        XCTAssertEqual(answers, [.alreadyPaired])
        XCTAssertTrue(slots.reservations.isEmpty)
        XCTAssertTrue(slots.legacy.pairRequests.isEmpty)
        router.forget(assistantID: a.hex, pairing: "phone")
        router.pair(code: try code(b)) { answers.append($0) }
        slots.advance()
        XCTAssertEqual(slots.legacy.pairRequests, [b.hex])
        slots.legacy.pairAnswer?(nil)
        slots.legacy.pairing = nil
        slots.legacy.show(b, computer: "Two", device: "again")
        XCTAssertEqual(router.chatID(for: b.hex), b.hex + ":again:0")
        XCTAssertEqual(router.messages(for: a.hex).first?.text, "One")
        router.deleteChat(assistantID: c.hex)
        XCTAssertTrue(router.messages(for: c.hex).isEmpty)
        XCTAssertEqual(router.messages(for: b.hex).first?.text, "Two")
        XCTAssertTrue(slots.reservations.isEmpty)
    }

    @MainActor
    func testIncompleteStartupDamagedCatalogAndIndependentRecovery() async throws {
        let slots = ManualSlots()
        let a = try key(1), b = try key(2), c = try key(3), d = try key(4)
        slots.legacy.show(a, computer: "One", device: nil)
        slots.legacy.stateKnown = false
        let child = slots.install(b)
        child.show(b, computer: "Two")
        let other = slots.install(c)
        other.show(c, computer: "Three", device: nil)
        slots.broken.insert(.additional(c))
        let router = slots.router()
        var changes = 0
        router.onChange = { changes += 1 }
        XCTAssertFalse(router.stateKnown)
        XCTAssertNotNil(router.notice)
        XCTAssertNotNil(router.capture(b.hex))
        router.pair(code: try code(a)) { XCTAssertEqual($0, .unreadable) }
        slots.advance()
        slots.legacy.stateKnown = true
        slots.legacy.onChange?()
        XCTAssertGreaterThan(changes, 0)
        XCTAssertEqual(router.messages(for: a.hex).first?.text, "One")
        XCTAssertFalse(router.stateKnown)
        router.compose("still here", for: b.hex)
        slots.broken = []
        router.recover()
        XCTAssertTrue(router.stateKnown)
        XCTAssertEqual(router.messages(for: c.hex).first?.text, "Three")
        XCTAssertNil(router.notice)
        slots.damagedCatalog = true
        router.recover()
        XCTAssertFalse(router.stateKnown)
        XCTAssertEqual(router.assistants.count, 3)
        XCTAssertEqual(router.composer(for: b.hex).text, "still here")
        router.pair(code: try code(d)) { XCTAssertEqual($0, .storage) }
        slots.advance()
        slots.damagedCatalog = false
        router.recover()
        child.stateKnown = false
        child.onChange?()
        XCTAssertFalse(router.stateKnown)
        XCTAssertNil(router.capture(b.hex))
        router.sendComposed(to: b.hex, compressTooLarge: false)
        XCTAssertTrue(child.sent.isEmpty)
        child.stateKnown = true
        child.onChange?()
        XCTAssertTrue(router.stateKnown)
        XCTAssertEqual(router.composer(for: b.hex).text, "still here")
        XCTAssertTrue(slots.reservations.isEmpty)
        XCTAssertEqual(slots.opens[.additional(b)], 1)
        XCTAssertEqual(slots.opens[.additional(c)], 2)
        child.notice = "two"
        other.notice = "three"
        other.pairingRemoved = "removed"
        XCTAssertEqual(router.notice, "two")
        router.dismissNotice()
        XCTAssertEqual(router.notice, "three")
        router.dismissPairingRemoved()
        XCTAssertNil(other.pairingRemoved)
    }

    /// One chat can't be opened. Another computer can be scanned all the
    /// same, but this one not a second time: it may still be connected.
    @MainActor
    func testUnreadableChatStopsOnlyItsOwnComputer() async throws {
        let slots = ManualSlots()
        let a = try key(1), b = try key(2), c = try key(3), d = try key(4)
        slots.legacy.show(a, computer: "One")
        slots.install(b).show(b, computer: "Two")
        slots.install(c).show(c, computer: "Three")
        slots.broken = [.additional(b)]
        slots.extra[c]?.stateKnown = false
        let router = slots.router()
        XCTAssertFalse(router.stateKnown)
        XCTAssertTrue(router.canScan)
        XCTAssertEqual(router.unreadableSlots, [.additional(b)])
        var answers: [PairingProblem?] = []
        for key in [b, c, d] {
            router.pair(code: try code(key)) { answers.append($0) }
            slots.advance()
        }
        XCTAssertEqual(answers, [.unreadable, .unreadable])
        XCTAssertEqual(slots.reservations, [d])
        XCTAssertEqual(slots.extra[d]?.pairRequests, [d.hex])
        slots.extra[d]?.pairAnswer?(nil)
        XCTAssertEqual(answers, [.unreadable, .unreadable, nil])
        XCTAssertEqual(slots.extra[b]?.pairRequests, [])
        XCTAssertEqual(slots.extra[c]?.pairRequests, [])
    }

    /// The way out: "Forget and delete" in the question about it.
    @MainActor
    func testUnreadableChatCanBeTriedAgainOrForgotten() async throws {
        let slots = ManualSlots()
        let a = try key(1), b = try key(2), c = try key(3)
        slots.legacy.show(a, computer: "One")
        slots.install(b).show(b, computer: "Two")
        slots.install(c).show(c, computer: "Three")
        slots.broken = [.additional(b), .additional(c)]
        let router = slots.router()
        XCTAssertNotNil(router.notice)
        XCTAssertEqual(router.unreadableChat, .additional(b))
        router.dismissNotice()
        XCTAssertNil(router.notice)
        XCTAssertNil(router.unreadableChat)
        await router.retryUnreadable()
        XCTAssertEqual(router.unreadableChat, .additional(b))
        slots.broken = [.additional(b)]
        router.recover()
        XCTAssertNotNil(router.capture(c.hex))

        // Not done: nothing changes, and it is asked again.
        slots.refusesForgetting = true
        router.dismissNotice()
        await router.forgetUnreadable(.additional(b))
        XCTAssertEqual(router.unreadableChat, .additional(b))
        slots.refusesForgetting = false
        // Never one that can be read.
        await router.forgetUnreadable(.additional(c))
        XCTAssertNotNil(router.capture(c.hex))
        await router.forgetUnreadable(.additional(b))
        XCTAssertEqual(slots.forgotten, [.additional(b)])
        XCTAssertTrue(router.stateKnown)
        XCTAssertNil(router.notice)
        slots.broken = []
        router.pair(code: try code(b)) { XCTAssertNil($0) }
        slots.advance()
        XCTAssertEqual(slots.reservations, [b])
        XCTAssertEqual(slots.extra[b]?.pairRequests, [b.hex])
    }

    @MainActor
    func testDuplicateOrWrongSlotAndHiddenHistoryFailClosed() async throws {
        let slots = ManualSlots()
        let a = try key(1), b = try key(2), c = try key(3)
        slots.legacy.show(a, computer: "One")
        let other = slots.install(a)
        other.show(a, computer: "Duplicate")
        let router = slots.router()
        XCTAssertFalse(router.stateKnown)
        XCTAssertEqual(router.ambiguousIDs, [a.hex])
        XCTAssertNotNil(router.notice)
        router.deleteChat(assistantID: a.hex)
        router.send(Draft(text: "no"), to: a.hex)
        XCTAssertTrue(slots.legacy.sent.isEmpty && other.sent.isEmpty)
        XCTAssertFalse(slots.legacy.messages(for: a.hex).isEmpty)
        XCTAssertFalse(other.messages(for: a.hex).isEmpty)
        slots.legacy.stateKnown = false
        slots.legacy.onChange?()
        XCTAssertNil(router.capture(a.hex), "A failed read cannot settle a conflict")
        slots.legacy.stateKnown = true
        slots.legacy.assistants = []
        slots.legacy.onChange?()
        XCTAssertTrue(router.stateKnown)
        other.assistants = []
        other.show(b, computer: "Wrong")
        XCTAssertFalse(router.stateKnown)
        XCTAssertNil(router.capture(b.hex))
        XCTAssertNil(router.capture(a.hex))
        router.pair(code: try code(b)) { XCTAssertEqual($0, .unreadable) }
        slots.advance()
        other.assistants = []
        other.show(a, computer: "Original")
        slots.refuseVerification = true
        router.pair(code: try code(c)) { XCTAssertEqual($0, .storage) }
        slots.advance()
        XCTAssertTrue(slots.reservations.isEmpty)
        XCTAssertTrue(slots.legacy.pairRequests.isEmpty)
        XCTAssertTrue(other.pairRequests.isEmpty)
    }

    @MainActor
    func testRecoveryAfterAmbiguousReservationDoesNotReplayOffer() async throws {
        let slots = ManualSlots()
        let a = try key(1), b = try key(2)
        slots.legacy.show(a, computer: "One")
        let router = slots.router()
        slots.failAfterReserve = true
        router.pair(code: try code(b)) { XCTAssertEqual($0, .storage) }
        slots.advance()
        XCTAssertFalse(router.stateKnown)
        XCTAssertNotNil(router.capture(a.hex))
        slots.failAfterReserve = false
        router.recover()
        let second = try XCTUnwrap(slots.extra[b])
        XCTAssertTrue(router.stateKnown)
        XCTAssertTrue(second.pairRequests.isEmpty)
        router.pair(code: try code(b)) { XCTAssertNil($0) }
        slots.advance()
        second.pairAnswer?(nil)
        XCTAssertEqual(second.pairRequests, [b.hex])
        XCTAssertEqual(slots.reservations, [b])
    }

    @MainActor
    func testEightAndSixteenSimultaneousLinksLifecycleAndRestart() async throws {
        for count in [8, 16] {
            let keys = try (1...count).map { try key($0) }
            func launch() -> ManualSlots {
                let stores = ManualSlots()
                for (i, key) in keys.enumerated() {
                    let child = i == 0 ? stores.legacy : stores.install(key)
                    child.show(key, computer: "Computer \(i / 8)")
                }
                return stores
            }
            let slots = launch()
            let router = slots.router()
            XCTAssertTrue(router.stateKnown)
            XCTAssertEqual(router.assistants.map(\.id), keys.map(\.hex))
            let targets = try keys.map { try XCTUnwrap(router.capture($0.hex)) }
            router.background()
            router.foreground()
            for (i, target) in targets.enumerated() {
                let child = try XCTUnwrap(router.activeLink(for: target) as? ManualLink)
                XCTAssertEqual(child.backgrounds, 1)
                XCTAssertEqual(child.foregrounds, 1)
                router.compose(String(i), for: target.assistant)
            }
            for (i, target) in targets.enumerated() {
                XCTAssertEqual(router.composer(for: target.assistant).text, String(i))
            }
            XCTAssertEqual(slots.opens.values.reduce(0, +), count)
            let last = try XCTUnwrap(targets.last)
            router.forget(assistantID: last.assistant, pairing: last.pairing)
            slots.legacy.history[keys[0].hex]?[0].delivery = .seen
            slots.legacy.onChange?()
            let restarted = slots.restart().router()
            XCTAssertEqual(restarted.assistants.map(\.id), router.assistants.map(\.id))
            XCTAssertEqual(restarted.messages(for: keys[0].hex).first?.delivery, .seen)
            XCTAssertEqual(restarted.messages(for: last.assistant).first?.delivery, .waiting)
            XCTAssertNil(restarted.capture(last.assistant))
            for target in targets.dropLast() {
                XCTAssertEqual(restarted.chatID(for: target.assistant), target.chat)
                XCTAssertNil(restarted.activeLink(for: target))
            }
            XCTAssertTrue(slots.reservations.isEmpty)
        }
    }
}
