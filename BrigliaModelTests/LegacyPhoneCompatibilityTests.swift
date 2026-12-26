import BrigliaLink
import Foundation
import PeerCore
import XCTest

// CLI 0.2.86, 411626ae7d71f364a07e76ec2d7f50566c86192f
// TelegramConcierge/Services/PhoneStateSnapshot.swift:34-76,97-230,345-355
// ConversationManager+MultiAssistant.swift:29-55 and UpgradeStatus.swift:43-65,86-104.
// PhoneLink/PhoneLinkService.swift:2112-2125,2155-2188,2430-2475 separates
// chat delivery, numbered command/route results and unnumbered state.
// PeerAssistant.state supplies the request ID, v=1, requested sections and phones.
// These synthetic sections replace its defaults before even the first pairing.
// This exercises today's Link on both ends. No historical parser, manager,
// provider, update service or settings writer runs here.
private enum LegacyReply {
    static let model = "deepseek/deepseek-v4.1-flash-1214"
    static let alternate = "deepseek/deepseek-v4.1-flash-1017"
    static func route(_ model: String) -> LinkJSON {
        .object([
            .init("provider", .string("openrouter")), .init("model", .string(model)),
            .init("effort", .string("high")), .init("basis", .string(model == alternate ? "or-fedcba9876543210" : "or-0123456789abcdef"))
        ])
    }
    static let summary = "Assistant: Bree (profile default) · others: Work running"
    static let notice = "Computer-wide update and security notices are sent by this assistant."
    static let sections = ["status", "settings", "providers", "servers", "models", "hosts", "assistants", "phones"]

    /// `old`: CLI 0.2.83. It says its version and nothing about updates.
    static func document(afterChange: Bool = false, old: Bool = false) throws -> [String: LinkJSON] {
        let current = afterChange ? alternate : model
        let host = afterChange ? "Together" : "Fireworks"
        let chosen = route(current)
        let basis = try XCTUnwrap(chosen.member("basis")?.stringValue)
        let lines = afterChange ? [summary] : [summary, notice]
        let revision = String(repeating: afterChange ? "d" : "b", count: 64)
        // PhoneKeys.swift:182-192, PhoneSignIn.swift:51-81. Revisions and
        // the display suffix are placeholders. There is no backing account.
        let body = try LinkJSON.parse("""
        {
          "status":{"activity":"idle","steps":[],"background":[],"stopping":[],"waiting_settings":[],
            "memory":"📊 Context: 12k/250k (5%)","route":\(chosen.encoded()),"version":"0.2.86",
            "update":"Automatic checks off.",
            "updates":{"schema":1,"assistant":"default","generation":null,"token":null,"upgrade_token":null,
              "cli":{"version":"0.2.86","latest":null,"check":"off","checked_at":null},
              "app":{"kind":"none","version":null,"offer":null,"check":"none","checked_at":null},
              "active":null,"can_update":false,"can_cancel":false}},
          "settings":{"keep_summaries":"10","prune_background":true,"archive_inline":false,
            "gpt_patch":true,"web_reading":"openrouter","free_search":true,"web_researcher":true,
            "helpers":true,"voice":"local","update_check":false,"your_name":"","assistant_name":"Bree",
            "route":\(chosen.encoded())},
          "providers":{"list":[
            {"id":"chatgpt","configured":false,"active":false,"logins":[]},
            {"id":"opencode","configured":false,"active":false,"name":"OpenCode Go",
             "revision":"r1-\(String(repeating: "a", count: 64))","key_set":false,"pending":false},
            {"id":"openrouter","configured":true,"active":true,"model":"\(current)","effort":"high",
             "name":"OpenRouter","revision":"r1-\(revision)",
             "key_set":true,"key_last4":"demo","pending":false},
            {"id":"openai","configured":false,"active":false,"name":"OpenAI API (Responses)",
             "revision":"r1-\(String(repeating: "c", count: 64))","key_set":false,"pending":false}]},
          "servers":{"list":[]},
          "models":{"provider":"openrouter","list":[
            {"id":"\(model)","label":"DeepSeek V4.1 Flash 1214"},
            {"id":"\(alternate)","label":"DeepSeek V4.1 Flash 1017"}],"other_allowed":true},
          "hosts":{"applies":true,"model":"\(current)","state":"auto_pinned","hosts":["\(host)"],
            "choices":["default","automatic"],"preset_host":"\(host)","basis":"\(basis)"},
          "assistants":{"lines":\(LinkJSON.array(lines.map(LinkJSON.string)).encoded())}
        }
        """, maximumBytes: 24_000)
        var sections = Dictionary(uniqueKeysWithValues: try XCTUnwrap(body.members).map { ($0.name, $0.value) })
        if old {
            let status = try XCTUnwrap(sections["status"]?.members).filter { !["version", "updates"].contains($0.name) }
            sections["status"] = .object(status + [.init("version", .string("0.2.83"))])
        }
        return sections
    }
}

// A text-only exchange has no use for even temporary attachment copies.
private final class LegacyNoFiles: FileVault {
    func keep(_ bytes: [UInt8], scope: ChatScope, id: String) throws { throw TestFailure.injected }
    func url(scope: ChatScope, id: String) -> URL? { nil }
    func has(scope: ChatScope, id: String) -> Bool { false }
    func erase(assistant: String, before: Int64?) throws {}
    func settle(scope: ChatScope, id: String) throws { throw TestFailure.injected }
}

// LiveLink is excluded from BrigliaModelTests. Bridge the model to the
// real front, keeping each computer's transport and storage independent.
private final class LegacyChatLink: AssistantEnrollmentEndpoint, EnrollmentPeer {
    let world = TestWorld(clock: ManualClock())
    let keys = MemoryKeyStore()
    let storage = MemoryLinkStorage(disk: MemoryDisk())
    let slot: LinkSlot
    let key: LinkPublicKey
    let chat: SQLiteChatStore
    let front: ChatFront
    var onChange: (() -> Void)?
    var requests: [ControlMessage] { world.act { _, peer, _ in peer.requests } }

    static func configuration(_ slot: LinkSlot, discovery: Bool) -> PhoneHost.Configuration {
        var config = PhoneHost.Configuration()
        config.runsTicker = false
        config.slot = slot
        config.assistantDiscovery = discovery
        config.files.vault = LegacyNoFiles()
        return config
    }

    init(hop: ManualHop, primary: Bool = true, old: Bool = false) throws {
        let world = self.world
        let key = world.act { _, peer, _ in peer.publicKey }
        self.key = key
        slot = primary ? .legacy : .additional(key)
        let url = try XCTUnwrap(URL(string: "%3Amemory%3A"))
        guard url.path == ":memory:" else { throw TestFailure.injected }
        self.chat = SQLiteChatStore(url: url, clock: world.clock, slot: slot, preparing: true)
        let document = try LegacyReply.document(old: old)
        world.act { _, peer, _ in
            peer.stateSections = document
            peer.refusesCaps = old
            peer.echo = true
            // ConversationManager+PhoneRequests.swift:69,145-195,305 and
            // CLI/Menu/PhoneRoutes.swift:149-181,203-225. Script results only.
            peer.resultFor = { request in
                if request.type == .command, request.text("line") == "/spend" {
                    return (true, "done", ["No spending today."])
                }
                if request.type == .routeSet, request.text("model") == LegacyReply.alternate {
                    return (true, "applied", ["Model changed."])
                }
                XCTFail("Unexpected mutation on a legacy link")
                return (false, "unsupported", [])
            }
        }
        let config = Self.configuration(slot, discovery: true)
        let keys = self.keys, storage = self.storage, chat = self.chat
        front = ChatFront(hop: { hop.add($0) }) { report in
            PhoneHost(keys: keys, storage: storage, chat: chat, factory: world.factory,
                      clock: world.clock, configuration: config, report: report)
        }
        front.onChange = { [weak self] in self?.onChange?() }
    }

    var stateKnown: Bool { front.hasReported && !front.snapshot.indeterminate && !front.ended }
    @MainActor var enrollmentFront: ChatFront? { front }
    @MainActor var enrollmentLive: Bool {
        stateKnown && front.scope != nil && front.snapshot.phase == .paired &&
            front.snapshot.reconciled && front.snapshot.relaysUp > 0 && !front.snapshot.mustErase
    }
    var enrollmentVacant: Bool { false }
    var pendingEnrollmentDevice: String? { nil }
    func withdrawEnrollment(device: String) { XCTFail() }
    @MainActor func transfer(_ target: AssistantIdentity, using access: AssistantDesk.Access,
                             to destination: EnrollmentPeer, intent: EnrollmentIntent) async -> Bool {
        XCTFail("Legacy link entered enrollment")
        return false
    }
    var assistants: [Assistant] {
        guard stateKnown, let id = front.scope?.assistant, front.snapshot.phase == .paired else { return [] }
        let activity = RemoteMapping.assistantState(online: front.snapshot.reconciled && front.snapshot.relaysUp > 0,
            offlineSince: .distantPast, status: front.remote?.state?.status, stateAt: front.remote?.stateAt)
        return [Assistant(id: id, name: front.snapshot.assistantName, computer: "", version: "", state: activity,
                          unread: 0, preview: "", accent: .sage)]
    }
    func pairingID(for id: String) -> String? { front.pairing(with: id) }
    func chatID(for id: String) -> String? { pairingID(for: id) == nil ? nil : front.chatIdentity }
    func composerGeneration(for id: String) -> Int { front.deletions(of: id) }
    func markRead(assistantID id: String) { XCTAssertEqual(id, key.hex); front.view(assistant: nil) }
    func send(_ draft: Draft, to id: String) {
        XCTAssertEqual(id, key.hex)
        XCTAssertNotNil(front.send(draft.text))
    }
    func messages(for id: String) -> [ChatMessage] {
        front.display(for: id).live.compactMap { row in
            guard row.kind == .text, let uuid = UUID(uuidString: row.localID) else { return nil }
            return ChatMessage(id: uuid, row.direction == .outgoing ? .user : .assistant,
                               at: Date(timeIntervalSince1970: Double(row.sentAt) / 1000), row.text)
        }
    }
    func remote(for id: String) -> RemoteView? {
        guard id == key.hex, let report = front.remote else { return nil }
        return RemoteMapping.view(report)
    }
    func assistantOperations(for id: String) -> AssistantDesk.Report? { id == key.hex ? front.remote?.operations : nil }
    @MainActor func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access) async -> Bool {
        await front.assistantIntent(intent, using: access)
    }
    func settings(for id: String) -> AssistantSettings { RemoteMapping.settings(front.remote?.state) }
    func providers(for id: String) -> [ProviderOption] { RemoteMapping.providers(front.remote?.state) }
    func models(for id: String, providerID: String) -> [ModelOption] { remote(for: id)?.models ?? [] }
    func act(_ ask: RemoteDesk.Ask, assistantID id: String, chat: String?) -> UUID? {
        XCTAssertEqual(id, key.hex)
        return front.ask(ask, expected: chat)
    }
    func changeRoute(_ change: RouteChange.Change, assistantID id: String, chat: String?) -> UUID? {
        guard let route = remote(for: id)?.route else { return nil }
        return act(.route(.init(change: change, expect: route)), assistantID: id, chat: chat)
    }
}

// Unused model surfaces. In particular a new scan cannot rescue the fixture.
extension LegacyChatLink {
    var notice: String? { nil }
    var pairing: PairingWait? { nil }
    var pairingRemoved: String? { nil }
    func dismissNotice() { XCTFail() }
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) { XCTFail() }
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
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { [] }
    func relays(for id: String) -> [Relay] { [] }
    func addProvider(_ request: ProviderRequest, assistantID: String, completion: @escaping (ProviderCheck) -> Void) { XCTFail() }
    func removeProvider(_ providerID: String, assistantID: String) { XCTFail() }
    func chatGPTSignInURL(assistantID: String) -> URL { XCTFail(); return URL(string: "about:blank")! }
    func finishChatGPTSignIn(assistantID: String, completion: @escaping (ProviderCheck) -> Void) { XCTFail() }
    func rename(assistantID: String, to name: String) { XCTFail() }
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? { XCTFail(); return nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { XCTFail(); return nil }
    func refreshRemote(assistantID: String) { XCTFail() }
    func hostPicker(open: Bool, assistantID: String) { XCTFail() }
    func hostRetry(assistantID: String) { XCTFail() }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
}

private final class LegacyUpdateCache: UserDefaults {
    override func data(forKey key: String) -> Data? { nil }
    override func stringArray(forKey key: String) -> [String]? { nil }
    override func object(forKey key: String) -> Any? { nil }
    override func set(_ value: Any?, forKey key: String) {}
}

final class LegacyPhoneCompatibilityTests: XCTestCase {
    private let hop = ManualHop()

    @MainActor
    private func drain(_ event: String, until done: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        repeat {
            for _ in 0..<min(hop.count, 64) { hop.take(0)() }
            if done() { return }
            await Task.yield()
        } while clock.now < deadline
        XCTFail("Timed out waiting for \(event)")
        throw TestFailure.injected
    }

    // Establish the existing pairing separately, with discovery disabled.
    // The host the app opens must restore both the pairing and its history.
    @MainActor
    private func restore(_ link: LegacyChatLink, in store: AppStore) async throws {
        let world = link.world
        let hop = self.hop
        let config = LegacyChatLink.configuration(link.slot, discovery: false)
        let seed = ChatFront(hop: { hop.add($0) }) { report in
            PhoneHost(keys: link.keys, storage: link.storage, chat: link.chat, factory: world.factory,
                      clock: world.clock, configuration: config, report: report)
        }
        addTeardownBlock { [seedHost = seed.host, host = link.front.host] in
            await seedHost.stop()
            await host.stop()
            world.act { _, peer, _ in peer.stop() }
            world.settle()
            XCTAssertEqual(world.connections, 0)
        }
        await seed.host.start()
        try await seed.host.pair(payload: world.offer())
        try await drain("first ordinary state") { seed.snapshot.reconciled && seed.remote?.state != nil }
        XCTAssertNil(seed.remote?.operations.access)
        try world.act { _, peer, now in try peer.post("Before restart", now: now) }
        try await drain("saved legacy history") {
            seed.rows.map(\.text) == ["Before restart"] && world.device?.acknowledged == 1
        }
        let scope = try XCTUnwrap(seed.scope)
        await seed.host.stop()
        world.settle()
        XCTAssertEqual(world.connections, 0)
        XCTAssertEqual(link.requests.map(\.type), [.stateGet])
        world.clock.advance(seconds: 6)
        // The router and enrollment observer are already attached. Hold
        // all three reads so we can inspect the first connected state.
        world.act { _, peer, _ in peer.answerRequests = false }
        await link.front.host.start()
        try await drain("existing link with discovery outstanding") {
            link.enrollmentLive && link.front.remote?.operations.refreshing == true &&
                world.act { _, peer, _ in peer.requests.count >= 4 }
        }
        XCTAssertEqual(link.front.scope, scope)
        XCTAssertEqual(link.front.rows.map(\.text), ["Before restart"])
        let target = try XCTUnwrap(store.captureChat(link.key.hex))
        let reading = try XCTUnwrap(store.aiReport(for: target))
        XCTAssertTrue(reading.refreshing)
        XCTAssertNil(reading.directory)
        XCTAssertNil(reading.picker)
        XCTAssertNil(link.front.remote?.state)
        checkReads(link, since: 1, updates: false)
        world.act { _, peer, now in
            peer.answerRequests = true
            peer.answerHeldRequests(now: now)
        }
        try await drain("restored chat and both discovery replies") {
            link.front.remote?.state != nil && store.aiReport(for: target)?.refreshing == false
        }
        XCTAssertEqual(store.aiReport(for: target)?.access, reading.access)
        XCTAssertEqual(link.keys.saves, 1)
        XCTAssertEqual(world.act { _, peer, _ in peer.paired.count }, 1)
        XCTAssertEqual(world.device?.updatesUI, false)
    }

    // BrigliaLink/Sources/BrigliaLink/ControlTypes.swift:48-54,93-116,
    // ControlSchema.swift:82-84,97-125 and AssistantLink+Incoming.swift:407-432.
    // The old reader accepts unknown token values in caps, remembers only
    // updates_ui and has no host_query field. Check what actually arrived.
    private func checkReads(_ link: LegacyChatLink, since start: Int, updates: Bool) {
        let reads = link.requests.dropFirst(start)
        XCTAssertEqual(reads.count, 3)
        let expected: [([String], String?)] = [
            (LegacyReply.sections, updates ? "updates_ui" : nil),
            (["assistants"], "computer_v1"), (["providers"], "picker_v2")
        ]
        for (sections, cap) in expected {
            let matches = reads.filter { $0.value("sections") == .array(sections.map(LinkJSON.string)) }
            XCTAssertEqual(matches.count, 1)
            guard let request = matches.first else { continue }
            XCTAssertEqual(request.type, .stateGet)
            XCTAssertEqual(request.value("caps"), cap.map { LinkJSON.array([.string($0)]) })
            let fields = cap == nil ? ["t", "id", "sections"] : ["t", "id", "sections", "caps"]
            XCTAssertEqual(request.json.members?.map(\.name), fields)
        }
        XCTAssertEqual(Set(reads.compactMap(\.requestID)).count, 3)
    }

    @MainActor
    private func app(_ links: [LegacyChatLink]) async throws -> AppStore {
        let factory = AssistantLinkRouter.Factory(slots: { links.map(\.slot) },
            open: { slot in .init(link: try XCTUnwrap(links.first { $0.slot == slot })) },
            association: { key in links.first { $0.key == key }?.slot },
            reserve: { _ in XCTFail("Unexpected slot reservation"); throw TestFailure.injected },
            enrollmentAssociation: { _ in XCTFail("Unexpected enrollment lookup"); throw TestFailure.injected })
        let router = AssistantLinkRouter(factory: factory, now: { links[0].world.clock.current.seconds }, schedule: { $0() })
        router.observeEnrollment(firstKeys: true) { _, _ in
            XCTFail("Legacy reply scheduled automatic enrollment")
            return {}
        }
        let defaults = try XCTUnwrap(LegacyUpdateCache(suiteName: UUID().uuidString))
        let store = AppStore(link: router, isLive: true, updateDefaults: defaults)
        for link in links { try await restore(link, in: store) }
        XCTAssertTrue(router.enrollmentReady)
        return store
    }

    @MainActor
    private func providerPage(_ store: AppStore, target: AssistantTarget) throws -> ChatPresentation.Page {
        let entry = try XCTUnwrap(AIChoiceEntry(store: store))
        XCTAssertEqual(entry.anchor.chat, target)
        XCTAssertEqual(entry.label?.model, "DeepSeek V4.1 Flash 1214")
        XCTAssertEqual(entry.label?.effort, .high)
        XCTAssertFalse(entry.refreshing)
        XCTAssertNil(entry.context)
        let ui = ChatPresentation()
        ui.open(.provider(entry.anchor, entry.context), from: ChatOrigin(store), in: store)
        let page = try XCTUnwrap(ui.page)
        XCTAssertTrue(page.valid(in: store))
        guard case .provider(let anchor, nil) = page.content, anchor.chat == target else {
            XCTFail("Expected the original chat's Provider page")
            throw TestFailure.injected
        }
        return page
    }

    @MainActor
    func testRestoredLegacyChatCommandAndProviderChange() async throws {
        let link = try LegacyChatLink(hop: hop)
        let store = try await app([link])
        let target = try XCTUnwrap(store.target)
        XCTAssertEqual(target.assistant, link.key.hex)
        XCTAssertEqual(store.remote?.version, "0.2.86")
        XCTAssertEqual(store.remote?.phones.first?.thisPhone, true)
        XCTAssertEqual(store.providers.map(\.id), ["openrouter"])
        XCTAssertEqual(store.models.map(\.id), [LegacyReply.model, LegacyReply.alternate])
        XCTAssertEqual(store.remote?.hosts?.presetHost, "Fireworks")
        XCTAssertTrue(store.send(Draft(text: "After restart"), to: target))
        try await drain("accepted text and echo") {
            link.front.rows.contains { $0.text == "After restart" && $0.state == .accepted } &&
                store.messages.map(\.text) == ["Before restart", "After restart", "Echo: After restart"]
        }
        XCTAssertTrue(store.messages.allSatisfy { $0.chatTarget == target })
        XCTAssertEqual(link.world.texts, ["After restart"])
        let command = try XCTUnwrap(store.run(.spend, for: target))
        try await drain("numbered command reply") {
            store.remote?.presses.first { $0.id == command }?.outcome == .done(code: "done", lines: ["No spending today."])
        }
        let page = try providerPage(store, target: target)
        let change = try XCTUnwrap(store.changeRoute(.model(LegacyReply.alternate), for: page.origin.chat))
        try await drain("numbered route reply") {
            link.front.snapshot.unanswered == 0 &&
                store.remote?.presses.first { $0.id == change }?.outcome == .done(code: "applied", lines: ["Model changed."])
        }
        let writes = link.requests.filter { $0.type != .stateGet }
        XCTAssertEqual(writes.map(\.type), [.command, .routeSet])
        XCTAssertEqual(writes.first?.text("line"), "/spend")
        XCTAssertEqual(writes.first?.json.members?.map(\.name), ["t", "id", "line"])
        XCTAssertEqual(writes.last?.json.members?.map(\.name), ["t", "id", "model", "expect"])
        XCTAssertEqual(writes.last?.text("model"), LegacyReply.alternate)
        XCTAssertEqual(writes.last?.value("expect"), LegacyReply.route(LegacyReply.model))
        XCTAssertEqual(link.front.remote?.records.map(\.id), writes.compactMap(\.requestID))
        // The receipt and the next authoritative document are independent.
        let changed = try LegacyReply.document(afterChange: true)
        link.world.act { _, peer, _ in peer.stateSections = changed }
        link.world.clock.advance(seconds: 2)
        try link.world.act { _, peer, now in try peer.stateChanged(now: now) }
        try await drain("legacy route in refreshed settings") {
            store.settings.modelID == LegacyReply.alternate && store.aiReport(for: target)?.refreshing == false
        }
        let updated = try XCTUnwrap(AIChoiceEntry(store: store))
        XCTAssertEqual(updated.label?.model, "DeepSeek V4.1 Flash 1017")
        XCTAssertEqual(store.remote?.hosts?.presetHost, "Together")
        XCTAssertNil(updated.context)
        XCTAssertTrue(store.pairedComputers.isEmpty)
        XCTAssertEqual(store.target, target)
    }

    @MainActor
    private func sharedChats(_ store: AppStore) throws -> [String]? {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-share-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let previous = ShareIntake.owedDefaults
        ShareIntake.owedDefaults = try XCTUnwrap(LegacyUpdateCache(suiteName: UUID().uuidString))
        ShareIntake.forgetSeenDeletionsForTesting()
        defer {
            ShareIntake.owedDefaults = previous
            ShareIntake.forgetSeenDeletionsForTesting()
            try? FileManager.default.removeItem(at: folder)
        }
        let root = folder.appendingPathComponent("group")
        XCTAssertTrue(ShareIntake.publishTargets(store: store, root: root))
        return ShareIntake.OpenOffer(store: store, root: root)?.choices.map(\.name)
    }

    /// `restore` holds back the first state. No time passes after it: a
    /// question still waiting for its answer would wait for good here.
    @MainActor
    func testAComputerThatIgnoresTheQuestionsIsUsableFromItsFirstState() async throws {
        let link = try LegacyChatLink(hop: hop, old: true)
        let store = try await app([link])
        let target = try XCTUnwrap(store.target)
        let world = link.world
        XCTAssertEqual(store.remote?.version, "0.2.83")
        _ = try providerPage(store, target: target)
        XCTAssertEqual(try sharedChats(store)?.count, 1)

        // Its settings change: only the ordinary question goes out, and
        // the line with the AI can still be tapped.
        let before = link.requests.count
        let first = try XCTUnwrap(link.front.remote?.state?.id)
        world.clock.advance(seconds: 2)
        try world.act { _, peer, now in try peer.stateChanged(now: now) }
        try await drain("the state after a change") {
            link.front.remote?.state?.id != first
        }
        XCTAssertEqual(link.requests.count, before + 1)
        XCTAssertNil(link.requests.last?.value("caps"))
        _ = try providerPage(store, target: target)
        XCTAssertEqual(try sharedChats(store)?.count, 1)

        // Updated, it is asked again without a new connection.
        let current = try LegacyReply.document()
        world.clock.advance(seconds: 2)
        try world.act { _, peer, now in
            peer.refusesCaps = false
            peer.stateSections = current
            try peer.stateChanged(now: now)
        }
        try await drain("the questions to the updated computer") {
            link.requests.count == before + 4 && store.remote?.version == "0.2.86" &&
                store.aiReport(for: target)?.refreshing == false
        }
        XCTAssertEqual(Set(link.requests.suffix(2).compactMap { $0.value("caps")?.encoded() }),
                       ["[\"computer_v1\"]", "[\"picker_v2\"]"])
    }

    @MainActor
    private func checkLegacyOnly(_ link: LegacyChatLink, in store: AppStore,
                                 target: AssistantTarget) async throws -> AssistantDesk.Access {
        let router = try XCTUnwrap(store.scannerRouter)
        let report = try XCTUnwrap(store.aiReport(for: target))
        let access = try XCTUnwrap(report.access)
        XCTAssertEqual(store.target, target)
        XCTAssertEqual(access.owner.scope, link.front.scope)
        XCTAssertEqual(access.owner.pairing, link.world.device?.pairingGeneration)
        XCTAssertTrue(link.enrollmentLive && router.enrollmentReady)
        XCTAssertTrue(router.canIssueFirstKey(from: try XCTUnwrap(router.capture(target.assistant))))
        XCTAssertFalse(report.refreshing)
        XCTAssertNil(report.directory)
        XCTAssertNil(report.picker)
        XCTAssertNil(report.hosts)
        XCTAssertNil(report.lookingUp)
        XCTAssertNil(report.pending)
        XCTAssertNil(report.enrolling)
        XCTAssertNil(report.enrollmentResult)
        XCTAssertTrue(store.pairedComputers.isEmpty)
        XCTAssertNil(AssistantSettingsScope(from: ChatOrigin(store), in: store))
        let panel = AssistantPanel(assistants: store.assistants, selected: target, computers: store.pairedComputers)
        XCTAssertEqual(panel.sections.count, 1)
        let section = try XCTUnwrap(panel.sections.first)
        XCTAssertEqual(section.rows.map(\.target), [target])
        XCTAssertNil(section.creation)
        XCTAssertNil(ChatPresentation().drawerAction(section, in: store))
        let form = NewAssistantFlow(store: store, link: router).prepare(.init(main: target, revision: "1"))
        XCTAssertEqual(form.state, .unsupported)
        XCTAssertNil(form.button)
        _ = try providerPage(store, target: target)

        // Even a caller supplying well-formed proposals and the current
        // reading cannot promote display text to a directory or picker.
        let before = link.requests
        let main = try AssistantIdentity(id: "default", generation: "first", key: link.key)
        let basis = try PickerBasis(computer: link.key, target: main, basis: String(repeating: "d", count: 64))
        let selection = try PickerSelection(provider: "openrouter", model: LegacyReply.alternate, effort: .high, host: .preset)
        let create = try AssistantOperation(operationID: "create", computer: link.key, target: main, revision: 1,
                                            action: .create(name: "Work", character: .ginger, choice: nil))
        let pick = try AssistantOperation(operationID: "pick", computer: link.key, target: main, revision: nil,
                                          action: .pick(.init(basis: basis.basis, selection: selection)))
        let query = try PickerHostQuery(context: basis, model: LegacyReply.alternate)
        for intent in [AssistantDesk.Intent.submit(create), .submit(pick), .hosts(query)] {
            let accepted = await router.assistantIntent(intent, using: access)
            XCTAssertFalse(accepted)
        }
        // Check a named assistant both before and after it has a public
        // key. Only the automatic observer can schedule a first key.
        let example = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        let proposedKeys: [LinkPublicKey?] = [nil, example]
        for key in proposedKeys {
            let extra = try AssistantIdentity(id: "work", generation: "second", key: key)
            let enrolled = await router.enrollAssistant(extra, using: access)
            XCTAssertFalse(enrolled)
        }
        hop.run()
        XCTAssertEqual(store.aiReport(for: target), report)
        XCTAssertEqual(link.requests, before)
        XCTAssertTrue(link.requests.allSatisfy { $0.type == .stateGet && !$0.has("host_query") })
        return access
    }

    @MainActor
    func testLegacyLinesAndProvidersStayUnprivilegedAcrossRefreshAndReconnect() async throws {
        let link = try LegacyChatLink(hop: hop)
        let store = try await app([link])
        let target = try XCTUnwrap(store.target)
        let world = link.world
        let front = link.front
        XCTAssertEqual(front.remote?.state?.assistants, [LegacyReply.summary, LegacyReply.notice])
        XCTAssertEqual(front.remote?.state?.providers?.first(where: \.active)?.id, "openrouter")
        let first = try await checkLegacyOnly(link, in: store, target: target)

        // PhoneLinkService.swift:2155-2188,2450-2475. The ordinary read now
        // advertises updates_ui. The legacy renderer can drop its notice.
        let beforeRefresh = link.requests.count
        let oldID = try XCTUnwrap(front.remote?.state?.id)
        world.clock.advance(seconds: 2)
        try world.act { _, peer, now in
            peer.stateSections["assistants"] = .object([.init("lines", .array([.string(LegacyReply.summary)]))])
            try peer.stateChanged(now: now)
        }
        try await drain("new ordinary state and completed rediscovery") {
            guard let remote = front.remote, let id = remote.state?.id, let access = remote.operations.access else { return false }
            return id != oldID && access != first && !remote.operations.refreshing
        }
        checkReads(link, since: beforeRefresh, updates: true)
        XCTAssertEqual(world.device?.updatesUI, true)
        XCTAssertEqual(front.remote?.state?.assistants, [LegacyReply.summary])
        let second = try await checkLegacyOnly(link, in: store, target: target)
        XCTAssertEqual(second.owner, first.owner)

        world.setOffline(true)
        world.dropConnections()
        try await drain("loss of the live reading") {
            front.snapshot.relaysUp == 0 && front.remote?.operations.access == nil
        }
        XCTAssertEqual(store.target, target)
        let previousID = try XCTUnwrap(front.remote?.state?.id)
        let beforeReconnect = link.requests.count
        world.setOffline(false)
        world.clock.advance(seconds: 6)
        await front.host.tick()
        world.tickAssistants()
        try await drain("reconnected legacy state and discovery") {
            guard let remote = front.remote, let id = remote.state?.id, let access = remote.operations.access else { return false }
            return link.enrollmentLive && id != previousID && access != second && !remote.operations.refreshing
        }
        checkReads(link, since: beforeReconnect, updates: true)
        let current = try await checkLegacyOnly(link, in: store, target: target)
        XCTAssertEqual(current.owner, first.owner)
        XCTAssertEqual(link.keys.saves, 1)
        XCTAssertEqual(world.act { _, peer, _ in peer.paired.count }, 1)
        store.send(Draft(text: "Still here"))
        try await drain("same chat after reconnect") {
            store.messages.map(\.text) == ["Before restart", "Still here", "Echo: Still here"] &&
                front.rows.first(where: { $0.text == "Still here" })?.state == .accepted
        }
        XCTAssertEqual(world.texts, ["Still here"])
        XCTAssertTrue(store.messages.allSatisfy { $0.chatTarget == target })
        XCTAssertTrue(link.requests.allSatisfy { $0.type == .stateGet && !$0.has("host_query") })
        await front.host.stop()
        XCTAssertEqual(try link.chat.assistantJournal(current.owner), AssistantJournal(owner: current.owner))
    }

    @MainActor
    func testLegacyProviderRefusalCannotFollowSelectionToNamesakeComputer() async throws {
        let first = try LegacyChatLink(hop: hop)
        let other = try LegacyChatLink(hop: hop, primary: false)
        let store = try await app([first, other])
        let original = try XCTUnwrap(store.captureChat(first.key.hex))
        let next = try XCTUnwrap(store.captureChat(other.key.hex))
        XCTAssertEqual(store.assistants.map(\.name), ["Bree", "Bree"])
        XCTAssertNotEqual(original.assistant, next.assistant)
        XCTAssertTrue(store.selectChat(original))
        let page = try providerPage(store, target: original)
        let untouched = other.requests
        first.world.act { _, peer, _ in
            peer.answerRequests = false
            peer.resultFor = { _ in (false, "stale", ["Settings changed elsewhere."]) }
        }
        let tag = try XCTUnwrap(store.changeRoute(.model(LegacyReply.alternate), for: page.origin.chat))
        try await drain("held route change") {
            first.world.act { _, peer, _ in peer.heldRequests.count == 1 }
        }
        XCTAssertTrue(store.selectChat(next))
        XCTAssertFalse(page.valid(in: store))
        XCTAssertNil(store.changeRoute(.effort("low"), for: page.origin.chat))
        XCTAssertNil(store.run(.spend, for: page.origin.chat))
        first.world.act { _, peer, now in
            peer.answerRequests = true
            peer.answerHeldRequests(now: now)
        }
        try await drain("numbered refusal at the original computer") {
            first.front.remote?.records.first { $0.tag == tag }?.phase ==
                .done(ok: false, code: "stale", lines: ["Settings changed elsewhere."])
        }
        XCTAssertEqual(store.target, next)
        XCTAssertTrue(store.remote?.presses.isEmpty == true)
        _ = try providerPage(store, target: next)
        store.send(Draft(text: "Only second"))
        try await drain("echo from the selected computer") {
            store.messages.map(\.text) == ["Before restart", "Only second", "Echo: Only second"]
        }
        XCTAssertTrue(first.world.texts.isEmpty)
        XCTAssertEqual(other.world.texts, ["Only second"])
        XCTAssertEqual(other.requests, untouched)
        XCTAssertEqual(first.requests.filter { $0.type != .stateGet }.map(\.type), [.routeSet])
        XCTAssertTrue(store.selectChat(original))
        XCTAssertFalse(page.valid(in: store))
        let press = try XCTUnwrap(store.remote?.presses.first { $0.id == tag })
        guard case .refused("stale", _, let lines) = press.outcome else {
            return XCTFail("Legacy refusal missing from original chat")
        }
        XCTAssertEqual(lines, ["Settings changed elsewhere."])
        XCTAssertEqual(store.settings.modelID, LegacyReply.model)
        XCTAssertEqual(store.messages.map(\.text), ["Before restart"])
    }
}
