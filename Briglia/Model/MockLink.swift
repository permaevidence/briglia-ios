import Foundation

func L(_ key: String) -> String { NSLocalizedString(key, comment: "") }

/// Sample data in memory. Stands in for the real transport so every screen
/// can be used and judged. It answers messages after a short pause so the
/// working state, Stop and mid-work messages can be tried by hand.
final class MockLink: AssistantLink {
    enum Scenario: String { case unpaired, idle, working, offline, empty }

    var onChange: (() -> Void)?
    private(set) var assistants: [Assistant] = []
    private var threads: [String: [ChatMessage]] = [:]
    private var settingsByID: [String: AssistantSettings] = [:]
    private var statusByID: [String: StatusSnapshot] = [:]
    private var pendingReply: DispatchWorkItem?
    private var providerList: [ProviderOption]
    #if DEBUG
    private var sampleRemote: RemoteView?
    private var sampleIntent = UUID()
    private var progression: UUID?
    private var updateOnDrag = false
    #endif

    /// `freshProviders` starts with no provider set up, to show the add flow.
    init(scenario: Scenario, freshProviders: Bool = false) {
        providerList = freshProviders ? [] : SampleData.providers
        guard scenario != .unpaired else { return }
        let now = Date()
        var bree = SampleData.bree
        var thread = scenario == .empty ? [] : SampleData.conversation(finished: scenario != .working)
        var status = SampleData.status(working: scenario == .working)
        switch scenario {
        case .working:
            bree.state = .working(step: L("Reading Quote-Huawei.pdf"), since: now.addingTimeInterval(-102))
        case .offline:
            bree.state = .offline(since: now.addingTimeInterval(-60 * 23))
            thread.append(ChatMessage(.user, at: now.addingTimeInterval(-90),
                                      L("Remind me tomorrow at 9 to send the meter reading."), delivery: .waiting))
        default:
            bree.state = .idle
        }
        #if DEBUG
        // (Build 6 investigation) a longer history, and a long reply that lands later.
        let d = UserDefaults.standard
        if let state = d.string(forKey: "demoUpdate") {
            status.steps = []
            status.jobs = []
            status.pendingChanges = []
            chatIDsForTesting[bree.id] = "sample-updates"
            let delay = d.double(forKey: "demoUpdateAfter")
            updateOnDrag = state == "scroll"
            showUpdate(delay > 0 || updateOnDrag ? "absent" : state)
            if delay > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.showUpdate(state) }
            }
        }
        if d.integer(forKey: "demoLongHistory") > 0, scenario != .empty {
            var long: [ChatMessage] = []
            let copies = d.integer(forKey: "demoLongHistory")
            for copy in 0..<copies {
                var earlier = SampleData.conversation(finished: true)
                // Each one a day before the next, or all of today.
                if d.bool(forKey: "demoDays") {
                    for i in earlier.indices { earlier[i].date -= Double(copies - copy) * 86_400 }
                }
                long += earlier
            }
            thread = long + thread
        }
        // Distinct, cheap accessibility labels for the window tests. Keep
        // the usual mixed-media history for the investigation and screenshots.
        if d.bool(forKey: "demoNumberedRows") {
            // With days, 25 rows each, counted from the newest: the first of
            // the 60 shown is in the middle of one.
            let count = thread.count, days = d.bool(forKey: "demoDays")
            thread = thread.indices.map {
                let back = days ? Double((count - 1 - $0) / 25) * 86_400 : 0
                return ChatMessage(.assistant, at: now.addingTimeInterval(-back), "History row \($0)")
            }
            let first = thread.count - ChatWindow.initial
            if first > 0, d.bool(forKey: "demoDelayedPortrait") {
                // The last message of the first page loaded above the reader.
                let video = FileShown(name: "Portrait.mp4", mime: "video/mp4", state: .kept(Self.portraitURL))
                thread[first - 1].attachments = [Attachment(kind: .file(video))]
                portraitRowID = thread[first - 1].id
            }
            if let change = d.string(forKey: "demoScrollChange") {
                if change == "reply" {
                    replyDuringLoad = true
                } else {
                    let id = bree.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                        self?.changeWhileReading(change, id: id)
                    }
                }
            }
        }
        if d.double(forKey: "demoWipeAfter") > 0 {
            let breeID = bree.id
            DispatchQueue.main.asyncAfter(deadline: .now() + d.double(forKey: "demoWipeAfter")) { [weak self] in
                guard let self else { return }
                // Same assistant, no intervening empty frame.
                self.threads[breeID] = (0..<92).map { ChatMessage(.assistant, at: Date(), "Replacement row \($0)") }
                self.chatIDsForTesting[breeID] = UUID().uuidString
                self.onChange?()
            }
        }
        if scenario == .working, d.double(forKey: "demoReplyAfter") > 0 {
            let breeID = bree.id
            DispatchQueue.main.asyncAfter(deadline: .now() + d.double(forKey: "demoReplyAfter")) { [weak self] in
                guard let self, let i = self.assistants.firstIndex(where: { $0.id == breeID }) else { return }
                self.assistants[i].state = .idle
                self.statusByID[breeID] = SampleData.status(working: false)
                let text = L("sample.quotes") + "\n\n" + L("sample.quotes") + "\n\n" + L("sample.backup")
                self.threads[breeID, default: []].append(ChatMessage(.assistant, at: Date(), text,
                    attachments: d.bool(forKey: "demoReplyChart") ? [Attachment(kind: .photo(.chart))] : []))
                self.onChange?()
            }
        }
        #endif
        assistants = [bree, SampleData.health]
        #if DEBUG
        // How many assistants the computer has, for the screens that differ.
        if d.integer(forKey: "demoAssistants") > 0 {
            assistants = Array((assistants + SampleData.more).prefix(d.integer(forKey: "demoAssistants")))
        }
        #endif
        threads[bree.id] = thread
        threads[SampleData.health.id] = SampleData.healthConversation
        settingsByID[bree.id] = AssistantSettings()
        var health = AssistantSettings(); health.modelID = "gpt-6-luna"; health.providerID = "chatgpt"; health.effort = .medium
        if freshProviders { status.pendingChanges = [] }
        settingsByID[SampleData.health.id] = health
        statusByID[bree.id] = status
        statusByID[SampleData.health.id] = SampleData.status(working: false)
    }

    #if DEBUG
    static let portraitURL = URL(string: "demo://scroll/portrait.mp4")!
    private(set) var portraitRowID: UUID?
    private var replyDuringLoad = false
    private(set) var erasedOtherVault = false

    func insertReplyDuringLoad(in id: String) {
        guard replyDuringLoad else { return }
        replyDuringLoad = false
        threads[id, default: []].append(ChatMessage(.assistant, at: Date(), "Reply during measurement"))
        onChange?()
    }

    private func changeWhileReading(_ change: String, id: String) {
        switch change {
        case "mirror":
            threads[id, default: []].append(ChatMessage(.user, at: Date(), "Message from another phone"))
        case "erase":
            threads[SampleData.health.id] = []
            NotificationCenter.default.post(name: .vaultErased, object: nil)
            erasedOtherVault = true
        default: return
        }
        onChange?()
    }
    #endif

    func messages(for id: String) -> [ChatMessage] { threads[id] ?? [] }
    func status(for id: String) -> StatusSnapshot { statusByID[id] ?? StatusSnapshot() }
    func settings(for id: String) -> AssistantSettings { settingsByID[id] ?? AssistantSettings() }
    func providers(for id: String) -> [ProviderOption] { providerList }
    func models(for id: String, providerID: String) -> [ModelOption] {
        SampleData.models(of: providerList.first { $0.id == providerID }?.kind ?? .openRouter)
    }
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { SampleData.models(of: kind) }

    func addProvider(_ request: ProviderRequest, assistantID: String, completion: @escaping (ProviderCheck) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            guard let self else { return }
            let key = request.key.trimmingCharacters(in: .whitespacesAndNewlines)
            if request.kind.needsKey, key.count < 12 {
                completion(.failed(String(format: L("provider.fail.key"), SampleData.name(of: request.kind))))
                return
            }
            if request.kind == .server, !request.address.lowercased().hasPrefix("http") {
                completion(.failed(L("provider.fail.server")))
                return
            }
            let detail = request.kind == .server ? request.address
                : String(format: L("Key ending in %@"), String(key.suffix(4)))
            let option = ProviderOption(id: request.replacing ?? request.kind.rawValue, kind: request.kind,
                                        name: request.name.isEmpty ? SampleData.name(of: request.kind) : request.name, detail: detail)
            self.providerList.removeAll { $0.id == option.id }
            self.providerList.append(option)
            self.onChange?()
            completion(.ok(option))
        }
    }

    /// Review state: a model change that waits for the current task.
    func showWaitingChange() {
        guard let id = assistants.first?.id else { return }
        settingsByID[id]?.modelID = "gpt-6-sol"
        statusByID[id]?.pendingChanges = [L("Model")]
    }

    func removeProvider(_ providerID: String, assistantID: String) {
        providerList.removeAll { $0.id == providerID }
        if settingsByID[assistantID]?.providerID == providerID, let next = providerList.first {
            settingsByID[assistantID]?.providerID = next.id
            settingsByID[assistantID]?.modelID = SampleData.models(of: next.kind).first?.id ?? ""
        }
        onChange?()
    }

    func chatGPTSignInURL(assistantID: String) -> URL { URL(string: "https://auth.openai.com/")! }

    func finishChatGPTSignIn(assistantID: String, completion: @escaping (ProviderCheck) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            let option = ProviderOption(id: "chatgpt", kind: .chatGPT, name: SampleData.name(of: .chatGPT), detail: L("Signed in · Plus plan"))
            self.providerList.removeAll { $0.id == option.id }
            self.providerList.append(option)
            self.onChange?()
            completion(.ok(option))
        }
    }
    func relays(for id: String) -> [Relay] { SampleData.relays }

    // The composer (sample data: kept per assistant, nothing more).
    private var composers: [String: ComposerState] = [:]
    func composer(for id: String) -> ComposerState { composers[id] ?? ComposerState() }
    func compose(_ text: String, for id: String) {
        composers[id, default: ComposerState()].text = text
        onChange?()
    }
    func record(_ on: Bool, for id: String) {
        composers[id, default: ComposerState()].recording = on
        onChange?()
    }
    func sendComposed(to id: String, compressTooLarge: Bool) {
        let state = composer(for: id)
        // (Media slice) as the real layer: an original over 50 MB is not sent
        // with "Full quality" on unless the user chose "Send compressed".
        if state.fullQualityTooLarge, !compressTooLarge { return }
        let text = state.text
        let files = state.files.map { file in
            var shown = file
            (shown.name, shown.size) = file.shown(fullQuality: state.fullQuality && !file.fullTooLarge)
            return shown
        }
        composers[id]?.text = ""
        composers[id]?.files = []
        composers[id]?.fullQuality = false
        if holdsFilesForTesting {
            leavingForTesting.formUnion(state.files.map(\.id))
            return
        }
        for file in state.files { ShareIntake.release(file.id, root: SharedStaging.root()) }
        let attachments = files.map { file in
            Attachment(kind: .document(name: file.name, detail: ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)))
        }
        send(Draft(text: text, attachments: attachments), to: id)
    }
    /// A test's host that has not answered for the files sent.
    var holdsFilesForTesting = false
    var leavingForTesting: Set<UUID> = []
    func filesLeaving(for id: String) -> Set<UUID> { leavingForTesting }
    func attach(_ file: PickedFile, for id: String) {
        guard composer(for: id).files.count < PickedFile.maximumCount else { return }
        composers[id, default: ComposerState()].files.append(ComposerFile(picked: file))
        onChange?()
    }
    func detach(_ fileID: UUID, for id: String) {
        composers[id]?.files.removeAll { $0.id == fileID }
        if composers[id]?.files.isEmpty == true { composers[id]?.fullQuality = false }
        onChange?()
    }
    func setFullQuality(_ on: Bool, for id: String) {
        guard composers[id]?.files.isEmpty == false else { return }
        composers[id]?.fullQuality = on
        onChange?()
    }
    func sendRecording(_ audio: PickedFile?, to id: String, compressTooLarge: Bool, voiceOnly: Bool) {
        composers[id]?.recording = false
        // (Build 5) as the real layer: the files in the composer go first,
        // with the typed text, then the voice note.
        if !voiceOnly, composer(for: id).files.isEmpty == false {
            sendComposed(to: id, compressTooLarge: compressTooLarge)
        }
        send(Draft(voice: VoiceNote(seconds: 7, transcript: nil)), to: id)
    }

    func send(_ draft: Draft, to id: String) {
        guard let index = assistants.firstIndex(where: { $0.id == id }) else { return }
        let offline = assistants[index].state.isOffline
        let message = ChatMessage(.user, at: Date(), draft.text, attachments: draft.attachments,
                                  voice: draft.voice, delivery: offline ? .waiting : .sent)
        threads[id, default: []].append(message)
        onChange?()
        guard !offline else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            self?.mutate(message.id, in: id) { $0.delivery = .seen }
            if let i = self?.assistants.firstIndex(where: { $0.id == id }), self?.assistants[i].state == .idle {
                self?.assistants[i].state = .working(step: L("Thinking"), since: Date())
            }
            self?.onChange?()
        }
        pendingReply?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let i = self.assistants.firstIndex(where: { $0.id == id }) else { return }
            self.assistants[i].state = .idle
            self.threads[id, default: []].append(ChatMessage(.assistant, at: Date(),
                L("This is the demo, so nothing was sent to a computer. Once you pair the app with your own Briglia, I answer here.")))
            self.onChange?()
        }
        pendingReply = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    func choose(_ choice: Choice, in messageID: UUID, assistantID: String) {
        mutate(messageID, in: assistantID) { $0.chosen = choice.title }
        onChange?()
    }

    func retry(_ messageID: UUID, assistantID: String) {
        mutate(messageID, in: assistantID) { $0.delivery = .sending }
        onChange?()
    }

    func stop(assistantID: String) {
        pendingReply?.cancel()
        guard let i = assistants.firstIndex(where: { $0.id == assistantID }), assistants[i].state.isWorking else { return }
        assistants[i].state = .idle
        statusByID[assistantID]?.jobs = []
        threads[assistantID, default: []].append(ChatMessage(.assistant, at: Date(),
            L("Stopped. I had read two of the three quotes; nothing was changed on your computer."), origin: .notice))
        onChange?()
    }

    func perform(_ action: AssistantAction, assistantID: String) {
        switch action {
        case .freeMemory: statusByID[assistantID]?.memoryUsed = 41
        case .update: statusByID[assistantID]?.updateAvailable = nil
        case .raiseLimit(let amount):
            if let limit = settingsByID[assistantID]?.dailyLimit { settingsByID[assistantID]?.dailyLimit = limit + amount }
        case .restart, .saveBackup, .refreshIdentity: break
        }
        onChange?()
    }

    func update(_ settings: AssistantSettings, assistantID: String) {
        let old = settingsByID[assistantID]
        settingsByID[assistantID] = settings
        // Model, provider and effort changes wait for the current task, as in the CLI.
        let working = assistants.first { $0.id == assistantID }?.state.isWorking == true
        if working, let old, old.providerID != settings.providerID || old.modelID != settings.modelID || old.effort != settings.effort {
            statusByID[assistantID]?.pendingChanges = [L("Model")]
        }
        onChange?()
    }

    func rename(assistantID: String, to name: String) {
        guard let i = assistants.firstIndex(where: { $0.id == assistantID }) else { return }
        assistants[i].name = name
        onChange?()
    }

    // Sample data: the screens show the prototype's values and actions.
    func remote(for assistantID: String) -> RemoteView? {
        #if DEBUG
        if assistantID == SampleData.bree.id { return sampleRemote }
        #endif
        return nil
    }
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? {
        #if DEBUG
        if remote(for: assistantID) != nil { return simulate(command) }
        #endif
        return nil
    }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { nil }
    func refreshRemote(assistantID: String) {}
    func hostPicker(open: Bool, assistantID: String) {}
    func hostRetry(assistantID: String) {}
    /// Sample data has no chats of the computer; a test may give one
    /// (round 1, R2: questions bound to their chat).
    var chatIDsForTesting: [String: String] = [:]
    func chatID(for assistantID: String) -> String? { chatIDsForTesting[assistantID] }
    /// (Media slice) the tests' count of local deletions.
    var composerGenerationsForTesting: [String: Int] = [:]
    func composerGeneration(for assistantID: String) -> Int { composerGenerationsForTesting[assistantID, default: 0] }
    /// (Build 5) the sample data always knows; a test may say otherwise.
    var stateKnownForTesting = true
    var stateKnown: Bool { stateKnownForTesting }
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? {
        if case .command(let command) = ask, chat == chatID(for: assistantID) {
            return run(command, assistantID: assistantID)
        }
        if case .stop = ask { stop(assistantID: assistantID) }
        return nil
    }
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? { nil }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { nil }

    func markRead(assistantID: String) {
        guard let i = assistants.firstIndex(where: { $0.id == assistantID }) else { return }
        assistants[i].unread = 0
        onChange?()
    }

    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) {
        if assistants.isEmpty {
            assistants = [SampleData.bree]
            threads[SampleData.bree.id] = []
            settingsByID[SampleData.bree.id] = AssistantSettings()
            statusByID[SampleData.bree.id] = SampleData.status(working: false)
            onChange?()
        }
        completion(nil)
    }

    var pairing: PairingWait? { nil }
    func cancelPairing() {}
    var pairingRemoved: String? { nil }
    func dismissPairingRemoved() {}
    var notice: String? { nil }
    func dismissNotice() {}

    func deleteChat(assistantID: String) {
        // The chat of an assistant this phone is no longer connected to
        // was all that was left of it: it goes, as on the real link layer.
        if assistants.first(where: { $0.id == assistantID })?.state.isDisconnected == true {
            assistants.removeAll { $0.id == assistantID }
            threads[assistantID] = nil
            composers[assistantID] = nil
        } else {
            threads[assistantID] = []
        }
        onChange?()
    }

    func pairingID(for assistantID: String) -> String? { nil }

    /// As on the real link layer (`Retention.forgetErasesChat`): the
    /// pairing ends and the chat stays, readable, until it is deleted.
    func forget(assistantID: String, pairing: String?) {
        if Retention.forgetErasesChat {
            assistants.removeAll { $0.id == assistantID }
            threads[assistantID] = nil
        } else if let i = assistants.firstIndex(where: { $0.id == assistantID }) {
            assistants[i].state = .disconnected
        }
        composers[assistantID] = nil
        onChange?()
    }

    #if DEBUG
    func toggleUpdateDuringDrag() {
        guard updateOnDrag else { return }
        showUpdate(sampleRemote?.status?.updates == nil ? "offer-managed" : "absent")
    }
    #endif

    private func mutate(_ messageID: UUID, in assistantID: String, _ change: (inout ChatMessage) -> Void) {
        guard let i = threads[assistantID]?.firstIndex(where: { $0.id == messageID }) else { return }
        change(&threads[assistantID]![i])
    }
}

#if DEBUG
extension MockLink {
    private func showUpdate(_ state: String) {
        sampleRemote = Self.update(state, sampleIntent)
        onChange?()
    }

    /// What a computer reports of an update in this state.
    static func update(_ state: String, _ sample: UUID) -> RemoteView {
        let id = sample.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let offer = state.hasPrefix("offer-")
        let kind: UpdateBlock.Kind = state == "offer-none" ? .none : state == "offer-legacy" ? .legacyHost : .managed
        let check: UpdateBlock.Check = state == "checks-off" ? .off : state == "check-failed" ? .failed : .ok
        let latest = UpdateBlock.Latest(version: "0.2.85", security: state == "offer-security" ? .critical : .none)
        var block = UpdateBlock(schema: 1, assistant: state == "other" ? .other : .default,
                                token: String(id.prefix(16)), upgradeToken: id, generation: 1,
                                cli: .init(version: "0.2.84", latest: offer ? latest : nil, check: check),
                                app: .init(kind: kind, version: kind == .none ? nil : "0.1.4",
                                           offer: offer && kind == .managed ? .init(version: "0.1.5") : nil,
                                           check: kind == .managed ? .ok : .none),
                                canUpdate: offer, canCancel: false)
        var intent = UpdateBlock.Intent(id: id, steps: [])
        switch state {
        case "waiting", "accepted", "checking", "installing", "waiting-host":
            let host = state == "waiting-host"
            intent.steps = [.init(kind: host ? .app : .cli, state: host ? "waiting" : state, stepGen: 1)]
            if state == "waiting" || state == "accepted" { intent.waitingFor = .free }
            if host { intent.waitingFor = .host }
            block.active = intent
            block.canCancel = state != "installing"
        case "done", "partial", "failed", "changed", "cancelled":
            intent.outcome = state == "changed" ? "failed" : state
            switch state {
            case "done":
                block.cli.version = "0.2.85"
                block.app.version = "0.1.5"
                // The first post-install check hasn't run yet.
                block.app.check = .none
                intent.steps = [.init(kind: .cli, state: "done", outcome: "done", stepGen: 1)]
            case "partial":
                block.cli.version = "0.2.85"
                block.canUpdate = true
                block.app.offer = .init(version: "0.1.5")
                block.upgradeToken = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                intent.steps = [.init(kind: .cli, state: "done", outcome: "done", stepGen: 1),
                                .init(kind: .app, state: "failed", outcome: "host_gone", stepGen: 1)]
            case "changed":
                intent.steps = [.init(kind: .cli, state: "superseded", outcome: "superseded", stepGen: 1)]
            case "cancelled":
                intent.steps = [.init(kind: .cli, state: "cancelled", outcome: "cancelled_user", stepGen: 1)]
            default:
                intent.steps = [.init(kind: .cli, state: "failed", outcome: "offline", stepGen: 1)]
            }
            block.settled = intent
        default: break
        }
        var remote = RemoteView()
        remote.loaded = true
        remote.version = block.cli.version
        remote.update = "Briglia 0.2.85 is available. Send /upgrade to install."
        remote.status = RemoteState.Status(version: remote.version, update: remote.update,
                                           updates: state == "absent" ? nil : block)
        return remote
    }

    private func simulate(_ command: PhoneCommand) -> UUID? {
        guard command.line != nil else { return nil }
        let tag = UUID()
        switch command {
        case .upgradeAll(let token, let admission):
            guard let block = sampleRemote?.status?.updates, block.canUpdate,
                  token == block.token, admission == block.upgradeToken else { return nil }
            progression = tag
            sampleIntent = UUID()
            showUpdate("waiting")
            for (seconds, state) in [(4, "checking"), (7, "installing"), (11, "done")] {
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self] in
                    guard let self, self.progression == tag else { return }
                    self.showUpdate(state)
                }
            }
        case .upgradeCancelID(let id):
            guard let block = sampleRemote?.status?.updates, block.canCancel, block.active?.id == id else { return nil }
            progression = nil
            showUpdate("cancelled")
        case .upgradeCheck:
            sampleIntent = UUID()
            showUpdate("offer-managed")
        default: return nil
        }
        return tag
    }
}
#endif
