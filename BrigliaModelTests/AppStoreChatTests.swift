import BrigliaLink
import Observation
import XCTest

/// Independent in-memory hosts. Both computers deliberately reuse their
/// display names, pairing label, message UUID and command receipt.
final class ChatHostStub: AssistantLink {
    static let receipt = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let key: LinkPublicKey
    var id: String { key.hex }
    var onChange: (() -> Void)?
    var stateKnown = true
    var state: AssistantState? = .idle
    var device = "phone"
    var chat = "chat"
    var generation = 0
    var reads = 0
    var unread = 0
    var draft = ComposerState()
    var history = [ChatMessage(id: ChatHostStub.receipt, .user, at: .distantPast, "retry", delivery: .failed)]
    var sent: [ComposerState] = []
    var retries: [UUID] = []
    var recordings: [PickedFile] = []
    var actions: [RemoteDesk.Ask] = []
    var view = RemoteView()
    var pairing: PairingWait?
    var pairingRemoved: String?
    var answer: ((PairingProblem?) -> Void)?
    var notice: String?

    init(_ number: UInt8) throws {
        key = try LinkSecretKey(bytes: Array(repeating: 0, count: 31) + [number]).publicKey
    }

    var assistants: [Assistant] {
        guard let state else { return [] }
        return [Assistant(id: id, name: "Same", computer: "Computer", version: "", state: state,
                          unread: unread, preview: "", accent: .sage)]
    }
    func pairingID(for id: String) -> String? { state == nil || state == .disconnected ? nil : device }
    func chatID(for id: String) -> String? { pairingID(for: id) == nil ? nil : chat }
    func composerGeneration(for id: String) -> Int { generation }
    func messages(for id: String) -> [ChatMessage] { history }
    func markRead(assistantID: String) {
        XCTAssertEqual(assistantID, id)
        reads += 1
        unread = 0
        onChange?()
    }
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) {
        answer = completion
        pairing = PairingWait(name: "Same", expires: Date(timeIntervalSince1970: 200))
        onChange?()
    }
    func cancelPairing() { pairing = nil; onChange?() }
    func dismissPairingRemoved() { pairingRemoved = nil }
    func dismissNotice() { notice = nil }
    func forget(assistantID: String, pairing: String?) {
        state = .disconnected
        draft = ComposerState()
        onChange?()
    }
    func deleteChat(assistantID: String) {
        generation += 1
        draft = ComposerState()
        history = []
        onChange?()
    }

    func composer(for id: String) -> ComposerState { draft }
    func compose(_ text: String, for id: String) { draft.text = text; onChange?() }
    func record(_ on: Bool, for id: String) { draft.recording = on; onChange?() }
    func setFullQuality(_ on: Bool, for id: String) { draft.fullQuality = on; onChange?() }
    func attach(_ file: PickedFile, for id: String) { draft.files.append(.init(picked: file)); onChange?() }
    func detach(_ fileID: UUID, for id: String) { draft.files.removeAll { $0.id == fileID }; onChange?() }
    func sendComposed(to id: String, compressTooLarge: Bool) {
        sent.append(draft)
        draft = ComposerState()
        onChange?()
    }
    func sendRecording(_ audio: PickedFile?, to id: String, compressTooLarge: Bool, voiceOnly: Bool) {
        if let audio { recordings.append(audio) }
        record(false, for: id)
    }
    func send(_ draft: Draft, to id: String) { sent.append(ComposerState(text: draft.text)) }
    func retry(_ messageID: UUID, assistantID: String) { retries.append(messageID) }
    func choose(_ choice: Choice, in messageID: UUID, assistantID: String) {}
    func stop(assistantID: String) { actions.append(.stop) }
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? {
        XCTAssertEqual(assistantID, id)
        XCTAssertEqual(chat, self.chat)
        actions.append(ask)
        return Self.receipt
    }
    func remote(for id: String) -> RemoteView? { view }
    func status(for id: String) -> StatusSnapshot { StatusSnapshot(pendingChanges: view.waitingSettings) }
    func settings(for id: String) -> AssistantSettings { AssistantSettings() }
    func providers(for id: String) -> [ProviderOption] { [] }
    func models(for id: String, providerID: String) -> [ModelOption] { [] }
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { [] }
    func relays(for id: String) -> [Relay] { [] }
    func perform(_ action: AssistantAction, assistantID: String) {}
    func update(_ settings: AssistantSettings, assistantID: String) {}
    func addProvider(_ request: ProviderRequest, assistantID: String, completion: @escaping (ProviderCheck) -> Void) {}
    func removeProvider(_ providerID: String, assistantID: String) {}
    func chatGPTSignInURL(assistantID: String) -> URL { URL(string: "about:blank")! }
    func finishChatGPTSignIn(assistantID: String, completion: @escaping (ProviderCheck) -> Void) {}
    func rename(assistantID: String, to name: String) {}
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? { nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? { nil }
    func refreshRemote(assistantID: String) {}
    func hostPicker(open: Bool, assistantID: String) {}
    func hostRetry(assistantID: String) {}
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { nil }
}

final class ChatFixture {
    let a: ChatHostStub
    let b: ChatHostStub
    let c: ChatHostStub
    var order: [LinkSlot] = []
    private var turns: [@MainActor () -> Void] = []

    init() throws {
        a = try ChatHostStub(1)
        b = try ChatHostStub(2)
        c = try ChatHostStub(3)
        order = [.legacy, .additional(b.key), .additional(c.key)]
        c.state = nil
    }

    @MainActor
    func router() -> AssistantLinkRouter {
        let factory = AssistantLinkRouter.Factory(slots: { self.order }, open: { slot in
            if slot == .legacy { return .init(link: self.a) }
            return .init(link: slot.assistant == self.b.key ? self.b : self.c)
        }, association: { .additional($0) }, reserve: { _ in throw LinkSlotFactory.Failure.unavailable })
        return AssistantLinkRouter(factory: factory, now: { 100 }, consent: { _ in true },
                                   schedule: { self.turns.append($0) })
    }

    @MainActor
    func handoff() {
        let work = turns
        turns.removeAll()
        for turn in work { turn() }
    }

    func code() throws -> String {
        try PairingOffer(assistant: c.key, relays: ["wss://relay.example"], secret: Array(repeating: 1, count: 16),
                         name: "Same", expiresAt: 200).payload()
    }
}

final class AppStoreChatTests: XCTestCase {
    private let file = PickedFile(data: Data([1]), name: "doc.txt", mime: "text/plain", kind: .file)
    private let note = PickedFile(data: Data([2]), name: "note.ogg", mime: "audio/ogg", kind: .voice)

    @MainActor
    func testSelectionSurvivesEnrollmentReorderingAndUnrelatedFailure() async throws {
        let links = try ChatFixture()
        let router = links.router()
        let store = AppStore(link: router, isLive: true)
        let a = try XCTUnwrap(store.target)
        let b = try XCTUnwrap(store.captureChat(links.b.id))
        XCTAssertNil(store.captureChat("Same"))
        XCTAssertTrue(store.selectChat(b))
        let intent = store.beginSelection()
        store.select(try XCTUnwrap(store.current))
        XCTAssertFalse(store.selectChat(a, ifUnchanged: intent))
        links.c.state = .idle
        links.order.swapAt(1, 2)
        router.recover()
        links.a.stateKnown = false
        links.a.onChange?()
        XCTAssertFalse(store.stateKnown)
        XCTAssertEqual(store.target, b)
        store.composerText = "kept"
        links.a.stateKnown = true
        links.a.onChange?()
        XCTAssertEqual(store.target, b)
        XCTAssertEqual(store.composerText, "kept")
        XCTAssertFalse(store.selectChat(a))
        XCTAssertEqual(links.a.reads, 0)
        XCTAssertEqual(links.c.reads, 0)
        XCTAssertFalse(store.markRead(a))
        let fresh = store.beginSelection()
        XCTAssertTrue(store.selectChat(store.captureChat(links.a.id), ifUnchanged: fresh))
        XCTAssertFalse(store.selectChat(b, ifUnchanged: fresh))
    }

    @MainActor
    func testUnreadCountsOnlyNewIncomingRowsOfTheBackgroundChat() async throws {
        let links = try ChatFixture()
        let store = AppStore(link: links.router(), isLive: true)
        let b = try XCTUnwrap(store.captureChat(links.b.id))
        links.b.history.append(ChatMessage(.assistant, at: .distantPast, "new"))
        links.b.onChange?()
        links.b.history.append(ChatMessage(.user, at: .distantPast, "mirrored"))
        links.b.onChange?()
        XCTAssertEqual(store.assistants.first { $0.id == links.b.id }?.unread, 1)
        XCTAssertEqual(store.currentID, links.a.id)
        XCTAssertNil(store.localSend)
        XCTAssertFalse(store.markRead(b))
        XCTAssertEqual(links.b.reads, 0)
        XCTAssertTrue(store.selectChat(b))
        XCTAssertEqual(store.current?.unread, 0)
        links.a.unread = 4
        links.a.onChange?()
        XCTAssertEqual(store.assistants.first { $0.id == links.a.id }?.unread, 4)
        XCTAssertEqual(links.a.reads, 0)
        XCTAssertEqual(links.b.reads, 1)
    }

    @MainActor
    func testDelayedDraftRetryAndConfirmationKeepTheirSourceAndScrollSignal() async throws {
        let links = try ChatFixture()
        let store = AppStore(link: links.router(), isLive: true)
        let a = try XCTUnwrap(store.target)
        let retry = try XCTUnwrap(store.messages.first)
        let origin = store.beginPicking()
        let photo = PickedFile(data: Data([4]), name: "large.jpg", mime: "image/jpeg", kind: .photo,
                               fullQuality: .tooLarge(PickedFile.maximumBytes + 1))
        store.composerText = "first"
        XCTAssertTrue(store.selectChat(store.captureChat(links.b.id)))
        XCTAssertEqual(store.messages.first?.id, retry.id)
        store.composerText = "second"
        store.attach(file)
        XCTAssertTrue(store.attachPrepared(photo, place: origin))
        store.setFullQuality(true, for: a)
        store.compose("caption", for: a)
        let expected = try XCTUnwrap(store.composer(for: a))
        XCTAssertEqual(expected.files.map(\.id), [photo.id])
        XCTAssertTrue(expected.fullQualityTooLarge)
        store.retry(retry)
        XCTAssertEqual(links.a.retries, [retry.id])
        XCTAssertTrue(links.b.retries.isEmpty)
        XCTAssertTrue(store.sendComposed(for: a, compressTooLarge: true, expected: expected))
        XCTAssertEqual(links.a.sent, [expected])
        XCTAssertTrue(links.b.sent.isEmpty)
        XCTAssertFalse(store.sendComposed(for: a, compressTooLarge: true, expected: expected))
        XCTAssertNil(store.localSend)
        XCTAssertEqual(store.composerText, "second")
        XCTAssertEqual(store.composerFiles.map(\.id), [file.id])
        XCTAssertFalse(store.composerFullQuality)
        XCTAssertFalse(store.stop(a))
        XCTAssertTrue(store.selectChat(a))
        XCTAssertEqual(store.localSend?.place, origin)
        XCTAssertTrue(store.stop(a))
        XCTAssertEqual(links.a.actions, [.stop])
        XCTAssertTrue(links.b.actions.isEmpty)
    }

    /// The work reports no progress. Its only queue change is removal on
    /// the main actor, immediately followed by delivery in that same turn.
    @MainActor
    private func drain(_ queue: MediaQueue, place: String) async {
        guard !queue.items(in: place).isEmpty else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            withObservationTracking {
                _ = queue.items(in: place)
            } onChange: {
                done.resume()
            }
        }
    }

    @MainActor
    func testRealQueueAfterSwitchAndReturnOrRemoval() async throws {
        for mode in ["away", "returned", "removed", "deleted"] {
            let links = try ChatFixture()
            let store = AppStore(link: links.router(), isLive: true)
            let a = try XCTUnwrap(store.target)
            let origin = store.beginPicking()
            let gate = Gate()
            let photo = PickedFile(data: Data([3]), name: "photo.jpg", mime: "image/jpeg", kind: .photo)
            XCTAssertTrue(store.prepare(name: photo.name, kind: .photo, origin: origin) { _ in
                await gate.wait()
                return .success(photo)
            })
            XCTAssertTrue(store.selectChat(store.captureChat(links.b.id)))
            store.composerText = "untouched"
            XCTAssertTrue(store.media.items(in: store.composerPlace).isEmpty)
            if mode == "removed" {
                links.a.state = nil
                links.a.onChange?()
                links.a.state = .idle
                links.a.onChange?()
                XCTAssertFalse(store.selectChat(a))
            } else if mode == "deleted" {
                links.a.deleteChat(assistantID: links.a.id)
            } else if mode == "returned" {
                XCTAssertTrue(store.selectChat(a))
            }
            await gate.open()
            await drain(store.media, place: origin)
            let valid = mode == "away" || mode == "returned"
            XCTAssertEqual(links.a.draft.files.map(\.id), valid ? [photo.id] : [], mode)
            XCTAssertEqual(store.notice == nil, valid, mode)
            XCTAssertEqual(links.b.draft, ComposerState(text: "untouched"), mode)
        }
    }

    @MainActor
    func testInvalidatingOneQueueCancelsOnlyItsWork() async throws {
        let links = try ChatFixture()
        let store = AppStore(link: links.router(), isLive: true)
        let first = store.beginPicking()
        let gate = Gate()
        let item = file
        XCTAssertTrue(store.prepare(name: "one", kind: .file, origin: first) { _ in
            await gate.wait()
            return .success(item)
        })
        XCTAssertTrue(store.selectChat(store.captureChat(links.b.id)))
        let second = store.beginPicking()
        XCTAssertTrue(store.prepare(name: "two", kind: .file, origin: second) { _ in
            await gate.wait()
            return .success(item)
        })
        links.a.chat = "different"
        links.a.onChange?()
        store.cancelInvalidMedia()
        XCTAssertTrue(store.media.items(in: first).isEmpty)
        XCTAssertEqual(store.media.items(in: second).count, 1)
        XCTAssertNotNil(store.notice)
        await gate.open()
        await drain(store.media, place: second)
        XCTAssertEqual(links.b.draft.files.map(\.id), [item.id])
        XCTAssertTrue(links.a.draft.files.isEmpty)
    }

    @MainActor
    func testRecordingWhileAwayAndCancellationAfterReplacement() async throws {
        let links = try ChatFixture()
        let store = AppStore(link: links.router(), isLive: true)
        let a = try XCTUnwrap(store.target)
        let origin = store.beginRecording()
        store.isRecording = true
        store.sendsPreparing += 1
        XCTAssertTrue(store.selectChat(store.captureChat(links.b.id)))
        XCTAssertFalse(store.stillRecording(origin))
        XCTAssertEqual(store.recordingOwner(origin), a)
        XCTAssertEqual(store.sendsPreparing, 1)
        XCTAssertTrue(store.finishRecording(note, origin: origin))
        store.sendsPreparing -= 1
        XCTAssertFalse(store.finishRecording(note, origin: origin))
        XCTAssertEqual(links.a.recordings, [note])
        XCTAssertTrue(links.b.recordings.isEmpty)
        XCTAssertNil(store.localSend)
        XCTAssertTrue(store.selectChat(a))
        let cancelled = store.beginRecording()
        store.isRecording = true
        store.cancelRecording()
        XCTAssertFalse(store.isRecording)
        XCTAssertFalse(store.finishRecording(note, origin: cancelled))
        let invalid = store.beginRecording()
        links.a.device = "other"
        links.a.onChange?()
        XCTAssertFalse(store.finishRecording(note, origin: invalid))
        XCTAssertNotNil(store.notice)
        XCTAssertEqual(links.a.recordings, [note])
        XCTAssertFalse(store.stop(a))
    }

    @MainActor
    func testForeignStoreAndDetachedHistoryAreNeverDestinations() async throws {
        let links = try ChatFixture()
        let store = AppStore(link: links.router(), isLive: true)
        let otherLinks = try ChatFixture()
        let other = AppStore(link: otherLinks.router(), isLive: true)
        let a = try XCTUnwrap(store.target)
        let place = store.beginPicking()
        let retry = try XCTUnwrap(store.messages.first)
        XCTAssertFalse(other.selectChat(a))
        XCTAssertFalse(other.send(Draft(text: "wrong"), to: a))
        XCTAssertFalse(other.attachPrepared(file, place: place))
        other.retry(retry)
        XCTAssertTrue(otherLinks.a.retries.isEmpty)
        XCTAssertTrue(otherLinks.a.sent.isEmpty)
        XCTAssertTrue(store.forget(a))
        let archive = try XCTUnwrap(store.target)
        XCTAssertEqual(store.currentID, a.assistant)
        XCTAssertNotEqual(a, archive)
        XCTAssertTrue(store.hasConnection)
        XCTAssertFalse(store.isRemote)
        XCTAssertEqual(store.messages.first?.id, retry.id)
        XCTAssertTrue(store.selectChat(archive))
        store.composerText = "read only"
        store.retry(retry)
        XCTAssertFalse(store.stop(archive))
        XCTAssertFalse(store.sendComposed(for: archive))
        XCTAssertFalse(store.attachPrepared(file, place: place))
        XCTAssertTrue(links.a.sent.isEmpty)
        XCTAssertTrue(links.a.retries.isEmpty)
        XCTAssertEqual(links.a.draft, ComposerState())
        links.a.state = .idle
        links.a.onChange?()
        XCTAssertFalse(store.attachPrepared(file, place: place))
        XCTAssertFalse(store.selectChat(archive))
        store.retry(retry)
        XCTAssertTrue(links.a.retries.isEmpty)
        XCTAssertFalse(store.stop(a))
        XCTAssertNil(store.localSend)
    }

    @MainActor
    func testPairingRequiresBothAcceptanceAndExactRowInEitherOrder() async throws {
        for earlyRow in [false, true] {
            let links = try ChatFixture()
            let store = AppStore(link: links.router(), isLive: true)
            var accepted = false
            store.pair(code: try links.code()) { accepted = $0 == nil }
            links.handoff()
            let answer = try XCTUnwrap(links.c.answer)
            if !earlyRow { answer(nil) }
            links.b.state = .connecting
            links.b.onChange?()
            XCTAssertEqual(store.currentID, links.a.id)
            links.c.pairing = nil
            links.c.state = .idle
            links.c.onChange?()
            if earlyRow {
                XCTAssertEqual(store.currentID, links.a.id)
                answer(nil)
            }
            XCTAssertTrue(accepted)
            XCTAssertEqual(store.currentID, links.c.id)
            XCTAssertEqual(links.c.reads, 1)
            links.c.onChange?()
            XCTAssertEqual(links.c.reads, 1)
        }
    }

    @MainActor
    func testFailureCancellationOrManualSelectionDefeatsLatePairing() async throws {
        for mode in ["failure", "cancel", "manual", "repeat", "expired", "replaced"] {
            let links = try ChatFixture()
            let store = AppStore(link: links.router(), isLive: true)
            var results: [PairingProblem?] = []
            store.pair(code: try links.code()) { results.append($0) }
            links.handoff()
            let answer = try XCTUnwrap(links.c.answer)
            switch mode {
            case "failure": answer(.storage)
            case "cancel": store.cancelPairing()
            case "manual":
                XCTAssertTrue(store.selectChat(store.captureChat(links.b.id)))
            case "repeat":
                XCTAssertTrue(store.selectChat(store.target))
            case "expired":
                answer(nil)
                links.c.cancelPairing()
            default:
                links.c.state = .idle
                links.c.onChange?()
                links.c.device = "new"
                links.c.onChange?()
            }
            links.c.pairing = nil
            links.c.state = .idle
            links.c.onChange?()
            answer(nil)
            XCTAssertEqual(results.count, 1)
            if mode == "failure" { XCTAssertEqual(results.first.flatMap { $0 }, .storage) }
            if mode == "cancel" { XCTAssertEqual(results.first.flatMap { $0 }, .withdrawn) }
            XCTAssertEqual(store.currentID, mode == "manual" ? links.b.id : links.a.id, mode)
            XCTAssertEqual(links.c.reads, 0)
        }
    }

    private func updates(_ version: String) -> UpdateBlock {
        UpdateBlock(schema: 1, assistant: .default, token: "abcdef0123456789",
                    upgradeToken: "0123456789abcdef0123456789abcdef", generation: 1,
                    cli: .init(version: version, check: .ok), app: .init(kind: .none, check: .ok),
                    canUpdate: true, canCancel: false)
    }

    @MainActor
    func testUpdateBaselinesAdmissionsAndPressesAreScoped() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let links = try ChatFixture()
        links.a.view.waitingSettings = ["pending"]
        links.a.view.status = .init(updates: updates("1.0"))
        links.b.view.status = .init(updates: updates("2.0"))
        let store = AppStore(link: links.router(), isLive: true, updateDefaults: defaults)
        let a = try XCTUnwrap(store.target)
        XCTAssertTrue(store.changeIsWaiting)
        let initialScope = store.updateScope
        let card = try XCTUnwrap(store.updateCard)
        let install = try XCTUnwrap(card.request(for: a, fromBanner: true))
        store.submit(install)
        XCTAssertEqual(store.updateCard?.pending, true)
        XCTAssertTrue(store.selectChat(store.captureChat(links.b.id)))
        XCTAssertFalse(store.changeIsWaiting)
        XCTAssertNil(card.request(for: store.target, fromBanner: true))
        store.submit(install)
        XCTAssertTrue(links.b.actions.isEmpty)
        XCTAssertEqual(store.updateCard?.pending, false)
        let second = try XCTUnwrap(store.updateCard?.request(for: store.target, fromBanner: false))
        store.submit(second)
        XCTAssertEqual(links.b.actions.count, 1)
        let press = RemoteView.Press(id: ChatHostStub.receipt, ask: .command(install.command), at: .distantFuture,
                                     outcome: .refused(code: "unknown", text: "", lines: []))
        links.a.view.presses = [press]
        links.b.view.presses = [press]
        links.a.onChange?()
        XCTAssertNil(store.updateCard?.bannerNote)
        store.lookAgain()
        XCTAssertNil(store.updateCard?.note)
        XCTAssertTrue(store.selectChat(a))
        XCTAssertTrue(store.changeIsWaiting)
        XCTAssertNotNil(store.updateCard?.bannerNote)
        store.submit(install)
        XCTAssertEqual(links.a.actions.count, 1)
        store.updateActions.close(try XCTUnwrap(card.closeKey), in: initialScope, defaults: defaults)
        XCTAssertNil(store.updateCard?.banner)
        links.b.view.presses = []
        links.b.view.status = .init(updates: updates("2.1"))
        links.b.onChange?()
        XCTAssertNotEqual(store.updateCard?.closeKey, "version.2.1")
        XCTAssertTrue(store.selectChat(store.captureChat(links.b.id)))
        XCTAssertEqual(store.updateCard?.closeKey, "version.2.1")
        links.a.generation += 1
        links.a.onChange?()
        XCTAssertTrue(store.selectChat(store.captureChat(links.a.id)))
        XCTAssertNotEqual(store.updateScope, initialScope)
        XCTAssertEqual(store.updateCard?.banner, .offer)
        XCTAssertNil(store.updateCard?.bannerNote)
        XCTAssertEqual(store.updateCard?.pending, false)
        store.submit(install)
        XCTAssertEqual(links.a.actions.count, 1)
    }

    @MainActor
    func testLegacyAndDemoSingleLinkBehavior() async throws {
        let host = try ChatHostStub(1)
        let store = AppStore(link: host, isLive: true)
        let original = try XCTUnwrap(store.target)
        store.composerText = "old"
        store.attach(file)
        store.sendComposed()
        XCTAssertEqual(host.sent.first?.text, "old")
        XCTAssertEqual(host.sent.first?.files.map(\.id), [file.id])
        host.chat = "after wipe"
        host.onChange?()
        XCTAssertFalse(store.standsInChat(original))
        XCTAssertFalse(store.send(Draft(text: "stale"), to: original))
        let demo = AppStore(link: MockLink(scenario: .unpaired))
        XCTAssertFalse(demo.isPaired)
        demo.pair(code: "demo") { XCTAssertNil($0) }
        XCTAssertTrue(demo.isPaired)
        demo.composerText = "draft"
        XCTAssertEqual(demo.composerText, "draft")

        let sample = AppStore(link: MockLink(scenario: .idle))
        let first = try XCTUnwrap(sample.target)
        let second = try XCTUnwrap(sample.assistants.last)
        XCTAssertTrue(sample.forget(first))
        XCTAssertEqual(sample.currentID, second.id)
        XCTAssertFalse(sample.stands(first))
    }
}
