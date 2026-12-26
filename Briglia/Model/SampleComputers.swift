#if DEBUG
import BrigliaLink
import Foundation

/// Sample computers with several assistants, for pictures and review:
///
///     -link demo -computers <case>
///
/// with the other arguments of `DebugRoute`. The pages, the store and the
/// router are the real ones. Only the connections stand in, and nothing
/// leaves the phone. A choice of an AI is carried out, every other change of
/// an assistant stays on its way. Invented names only.
@MainActor
enum SampleComputers {
    enum Case: String {
        /// One computer with one, three or eight assistants, and two computers.
        case one, several, eight, two
        /// One that is off and two that didn't start, with and without a chat.
        case halted
        /// The computer can't be reached. It let go of this iPhone, with one
        /// assistant and with several. An old chat was kept.
        case away, ended, expelled, kept
        /// Its list or its AI settings are on their way. It is busy.
        case loading, settling, busy
        /// One of its assistants hangs, so it refuses every change.
        case hung
        /// A version without a list, and an old Mac app.
        case old, oldapp
        /// A name of 40 characters, the most there can be. With `-demoUpdate`
        /// an update waits for it.
        case longest
        /// An update that waits for the one working (`-demoUpdate` for another state).
        case update
    }

    fileprivate struct Row {
        let name: String
        let character: AssistantCharacter
        var state = ComputerDirectory.State.free
        var unread = 0
        /// Its number, for its key. Nil: it never started.
        var key: UInt8?
        /// Only plain letters are allowed, and at most 24.
        var id: String { String(name.lowercased().filter { $0.isASCII && $0.isLetter }.prefix(24)) }
    }

    static func store() -> AppStore? {
        guard let name = UserDefaults.standard.string(forKey: "computers"), let sample = Case(rawValue: name),
              let links = try? connections(sample) else { return nil }
        let consent = ScannerConsent()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("sample-\(UUID().uuidString).json")
        let router = AssistantLinkRouter(factory: .init(
            slots: { links.map(\.slot) },
            open: { slot in
                guard let link = links.first(where: { $0.slot == slot }) else { throw LinkSlotFactory.Failure.unavailable }
                return .init(link: link)
            },
            association: { key in links.first { $0.key == key }?.slot },
            reserve: { _ in throw LinkSlotFactory.Failure.unavailable },
            removals: file), consent: consent.consume, scanner: consent)
        return AppStore(link: router, isLive: true, scannerConsent: consent)
    }

    private static func connections(_ sample: Case) throws -> [SampleConnection] {
        let bree = Row(name: "Bree", character: .bree, key: 1)
        let work = Row(name: "Work", character: .ginger, state: .working, key: 2)
        let health = Row(name: "Health", character: .tofu, unread: 2, key: 3)
        var rows = [bree, work, health]
        switch sample {
        case .one, .old, .kept, .ended, .loading: rows = [bree]
        case .eight:
            rows += [Row(name: "Travel", character: .domino, key: 4), Row(name: "Studio", character: .rigatoni, key: 5),
                     Row(name: "Family", character: .hugo, unread: 1, key: 6), Row(name: "Garden", character: .mango, key: 7),
                     Row(name: "Accounts", character: .verdi, key: 8)]
        case .halted:
            rows = [bree, Row(name: "Work", character: .ginger, state: .off, key: 2),
                    Row(name: "Garden", character: .verdi, state: .failed, key: 4), Row(name: "Studio", character: .mango, state: .failed)]
        case .longest:
            rows = [bree, Row(name: "Contabilità e documenti di tutta la casa", character: .ginger, state: .working, unread: 2, key: 2),
                    Row(name: "Studio", character: .mango, state: .off, key: 3)]
        default: break
        }
        var links = try computer(sample == .longest ? "MacBook Pro di Valentina" : "Mac mini", rows, sample, first: true)
        if sample == .two {
            links += try computer("Raspberry Pi", [Row(name: "Hugo", character: .hugo, key: 11),
                                                   Row(name: "Garden", character: .verdi, state: .working, unread: 1, key: 12)], sample)
        }
        if sample == .kept {
            // One with its picture, and one from before the app kept it.
            for (row, portrait) in [(Row(name: "Work", character: .ginger, key: 21), AssistantPanel.Portrait.ginger),
                                    (Row(name: "Health", character: .tofu, key: 22), nil)] {
                let old = try SampleConnection(row, computer: "MacBook", main: nil, first: false)
                old.state = .disconnected
                old.portrait = portrait
                links.append(old)
            }
        }
        return links
    }

    private static func computer(_ name: String, _ rows: [Row], _ sample: Case, first: Bool = false) throws -> [SampleConnection] {
        let main = try SampleConnection(rows[0], computer: name, main: nil, first: first)
        var links = [main]
        var entries = [try ComputerDirectory.Entry(identity: main.identity, character: rows[0].character, name: rows[0].name, state: rows[0].state)]
        for row in rows.dropFirst() {
            var identity = try AssistantIdentity(id: row.id, generation: row.id, key: nil)
            if row.key != nil {
                let link = try SampleConnection(row, computer: name, main: main.key, first: false)
                identity = link.identity
                links.append(link)
            }
            entries.append(try .init(identity: identity, character: row.character, name: row.name, state: row.state))
        }
        let reason: ComputerDirectory.Block? = rows.count == 8 ? .full : sample == .busy ? .busy : sample == .oldapp ? .updateHost : nil
        let list = try ComputerDirectory(computer: main.key, revision: 7, name: name, reason: reason, entries: entries)
        main.operations.directory = list
        main.operations.known = list
        for link in links { link.names = rows.map(\.name) }

        switch sample {
        case .loading:
            main.operations.directory = nil
            main.operations.known = nil
            main.operations.picker = nil
            main.operations.refreshing = true
        case .settling: main.operations.picker = nil
        case .hung: main.refuses = true
        case .old:
            main.operations = .init(access: main.operations.access)
            main.version = "0.2.86"
        case .away, .ended, .expelled:
            let kept = AssistantDesk.Report(computer: main.key, known: list)
            for link in links {
                link.state = .offline(since: Date().addingTimeInterval(-60 * 23))
                link.operations = link === main ? kept : .init(computer: main.key)
            }
            if sample != .away {
                let change = try AssistantOperation(operationID: "sample", computer: main.key, target: main.identity,
                                                    revision: 7, action: .edit(name: "Anna", character: nil))
                main.operations.receipt = try AssistantOperationResult(for: change, code: .revoked)
            }
        case .update, .longest:
            if let state = UserDefaults.standard.string(forKey: "demoUpdate") ?? (sample == .update ? "waiting" : nil) {
                main.update = MockLink.update(state, UUID()).status?.updates
            }
        default: break
        }
        return links
    }
}

/// The connection to one sample assistant.
private final class SampleConnection: ComputerRemovalEndpoint {
    let slot: LinkSlot
    let key: LinkPublicKey
    let identity: AssistantIdentity
    let row: SampleComputers.Row
    let computer: String
    var state: AssistantState
    var version = "0.2.87"
    var names: [String] = []
    var portrait: AssistantPanel.Portrait?
    var update: UpdateBlock?
    var refuses = false
    var operations = AssistantDesk.Report()
    var onChange: (() -> Void)?
    private let main: LinkPublicKey
    private var scope: ChatScope { ChatScope(assistant: key.hex, device: "sample", wipe: 1) }
    private var choice: PickerSelection
    private var text = ""
    private var unread: Int
    private var gone = false
    private var chat: [ChatMessage]

    init(_ row: SampleComputers.Row, computer: String, main: LinkPublicKey?, first: Bool) throws {
        key = try LinkSecretKey(bytes: Array(repeating: 0, count: 31) + [row.key ?? 0]).publicKey
        slot = first ? .legacy : .additional(key)
        identity = try AssistantIdentity(id: main == nil ? "default" : row.id, generation: row.id, key: key)
        self.main = main ?? key
        self.row = row
        self.computer = computer
        unread = row.unread
        switch row.state {
        case .working: state = .working(step: L("Reading Quote-Huawei.pdf"), since: Date().addingTimeInterval(-102))
        case .off, .failed: state = .offline(since: Date().addingTimeInterval(-60 * 23))
        default: state = .idle
        }
        choice = row.state == .working ? try .init(provider: "chatgpt", model: "gpt-6.2-sol", effort: .medium)
            : try .init(provider: "openrouter", model: "deepseek/deepseek-v4.1-flash", effort: .high, host: .preset)
        chat = main == nil ? SampleData.conversation(finished: true) : SampleData.healthConversation
        operations.computer = self.main
        try renew()
    }

    // MARK: Its AI

    private func models(of provider: String) throws -> [PickerModel] {
        let efforts: [PickerEffort] = [.low, .medium, .high, .xhigh]
        if provider == "chatgpt" {
            return try [("sol", "Sol"), ("astra", "Astra"), ("luna", "Luna")].map {
                try .init(id: "gpt-6.2-" + $0.0, label: "GPT-6.2 " + $0.1, efforts: efforts, defaultEffort: .medium)
            }
        }
        return try [("deepseek/deepseek-v4.1-flash", "DeepSeek V4.1 Flash"), ("moonshotai/kimi-k3", "Kimi K3")].map {
            try .init(id: $0.0, label: $0.1, efforts: efforts, defaultEffort: .high, host: .preset, preset: "fireworks")
        }
    }

    /// A new reading, as after every answer of a computer.
    private func renew(_ change: PickerSnapshot.Change? = nil) throws {
        var desk = AssistantDesk()
        desk.restore(AssistantJournal(owner: .init(scope: scope, pairing: 1)))
        desk.refresh()
        operations.access = desk.report.access
        let providers = try ["openrouter", "chatgpt"].map { id in
            let models = try models(of: id)
            let used = models.first { $0.id == choice.model }
            return try PickerProvider(id: id, label: RemoteMapping.name(ofProvider: id), model: (used ?? models[0]).id,
                                      effort: used == nil ? models[0].defaultEffort : choice.effort, models: models)
        }
        let basis = BlobCipher.sha256Hex(Array(choice.json.encoded().utf8))
        operations.picker = try PickerSnapshot(context: .init(computer: main, target: identity, basis: basis),
                                               providers: providers, active: choice.provider, change: change)
    }

    func assistantOperations(for id: String) -> AssistantDesk.Report? { operations }

    @MainActor
    func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access) async -> Bool {
        guard operations.access == access else { return false }
        switch intent {
        case .refresh, .retry: break
        case .hosts(let query):
            operations.lookingUp = query
            operations.hosts = nil
            later {
                $0.operations.lookingUp = nil
                guard let model = try $0.models(of: "openrouter").first(where: { $0.id == query.model }) else {
                    $0.operations.hosts = PickerHosts(query: query, failure: .unavailable)
                    return
                }
                $0.operations.hosts = try PickerHosts(query: query, model: model, rows: [
                    .init(slug: "fireworks", name: "Fireworks", degraded: false),
                    .init(slug: "deepseek", name: "DeepSeek", degraded: false),
                    .init(slug: "together", name: "Together", degraded: false)])
            }
        case .submit(let operation):
            operations.pending = operation
            if refuses {
                later {
                    $0.operations.pending = nil
                    $0.operations.receipt = try AssistantOperationResult(for: operation, code: .busy)
                }
            }
            guard !refuses, case .pick(let pick) = operation.action else { break }
            later {
                $0.operations.pending = nil
                let waits = $0.state.isWorking
                if !waits { $0.choice = pick.selection }
                try $0.renew(.init(operationID: operation.operationID, status: waits ? .pending : .applied, selection: pick.selection))
            }
        }
        onChange?()
        return true
    }

    private func later(_ work: @escaping (SampleConnection) throws -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            try? work(self)
            self.onChange?()
        }
    }

    // MARK: The assistant and its chat

    var stateKnown: Bool { true }
    var assistants: [Assistant] {
        gone ? [] : [Assistant(id: key.hex, name: row.name, computer: computer, version: version, state: state, unread: unread,
                               preview: "", accent: main == key ? .chestnut : .sage, portrait: portrait)]
    }
    func pairingID(for id: String) -> String? { state.isDisconnected ? nil : scope.device }
    func chatID(for id: String) -> String? { state.isDisconnected ? nil : ChatFront.identity(scope) }
    func composerGeneration(for id: String) -> Int { 0 }
    func messages(for id: String) -> [ChatMessage] { chat }
    func markRead(assistantID: String) { unread = 0 }
    func composer(for id: String) -> ComposerState { ComposerState(text: text) }
    func compose(_ text: String, for id: String) { self.text = text; onChange?() }

    @MainActor
    func remove(assistant: String, pairing: String, erase: Bool) async -> Bool {
        try? await Task.sleep(nanoseconds: 700_000_000)
        gone = erase
        state = .disconnected
        onChange?()
        return true
    }
    func forget(assistantID: String, pairing: String?) { state = .disconnected; onChange?() }
    func deleteChat(assistantID: String) { chat = []; gone = state.isDisconnected; onChange?() }

    // MARK: Status and Settings

    private var reported: RemoteState {
        let route = RemoteState.Route(provider: choice.provider, route: choice.provider == "chatgpt" ? "siwc" : nil,
                                      model: choice.model, effort: choice.effort.rawValue)
        var out = RemoteState(id: "sample", version: 1)
        out.status = RemoteState.Status(working: state.isWorking, steps: [L("Looked in Documents/Quotes"), L("Read three quotes")],
                                        memory: "📊 Context: 45k/250k (18%)", route: route, version: version, updates: update)
        out.settings = RemoteState.Settings(keepSummaries: "10", pruneBackground: true, archiveInline: false, gptPatch: true,
                                            webReading: "openrouter", freeSearch: false, webResearcher: true, helpers: true,
                                            voice: "local", updateCheck: true, yourName: "Anna", assistantName: row.name, route: route)
        out.providers = [
            .init(id: "openrouter", configured: true, active: choice.provider == "openrouter", model: "deepseek/deepseek-v4.1-flash",
                  name: "OpenRouter", revision: "1", keySet: true, keyLastFour: "4f2a"),
            .init(id: "chatgpt", configured: true, active: choice.provider == "chatgpt", model: "gpt-6.2-sol", name: "ChatGPT", revision: "1",
                  logins: [.init(route: "official", login: "anna@example.com", selected: true, plan: "Plus")]),
        ]
        out.servers = []
        out.models = .init(provider: choice.provider, list: ((try? models(of: choice.provider)) ?? []).map { .init(id: $0.id, label: $0.label) },
                           otherAllowed: true)
        out.phones = [.init(name: "iPhone", pairedAt: Int64(Date().timeIntervalSince1970) - 86_400 * 9, thisPhone: true, connected: true)]
        out.assistants = names
        return out
    }

    func remote(for id: String) -> RemoteView? {
        guard !state.isDisconnected else { return nil }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        return RemoteMapping.view(.init(scope: scope, state: state.isOffline ? nil : reported, stateAt: now, stateAskedAt: now))
    }
    func status(for id: String) -> StatusSnapshot {
        RemoteMapping.liveStatus(paired: !state.isDisconnected, view: remote(for: id), relaysOnline: 3, relaysTotal: 3)
    }
    func settings(for id: String) -> AssistantSettings { RemoteMapping.settings(state.isOffline ? nil : reported) }
    func providers(for id: String) -> [ProviderOption] { RemoteMapping.providers(state.isOffline ? nil : reported) }
    func models(for id: String, providerID: String) -> [ModelOption] { providerID == choice.provider ? remote(for: id)?.models ?? [] : [] }
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { [] }
    func relays(for id: String) -> [Relay] { SampleData.relays }

    // MARK: What the samples don't do

    var pairing: PairingWait? { nil }
    var pairingRemoved: String? { nil }
    var notice: String? { nil }
    func record(_ on: Bool, for id: String) {}
    func attach(_ file: PickedFile, for id: String) {}
    func detach(_ fileID: UUID, for id: String) {}
    func setFullQuality(_ on: Bool, for id: String) {}
    func sendComposed(to id: String, compressTooLarge: Bool) {}
    func sendRecording(_ audio: PickedFile?, to id: String, compressTooLarge: Bool, voiceOnly: Bool) {}
    func send(_ draft: Draft, to id: String) {}
    func retry(_ messageID: UUID, assistantID: String) {}
    func choose(_ choice: Choice, in messageID: UUID, assistantID: String) {}
    func stop(assistantID: String) {}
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
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? { nil }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { nil }
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) { completion(.notACode) }
    func cancelPairing() {}
    func dismissPairingRemoved() {}
    func dismissNotice() {}
}
#endif
