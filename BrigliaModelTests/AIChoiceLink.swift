import BrigliaLink
import XCTest

/// One in-memory endpoint. Tests advance discovery, receipts and settlement
/// separately, just as a published reading can change between two gestures.
final class AIChoiceLink: AssistantLink {
    let key: LinkPublicKey
    let computer: LinkPublicKey
    let identity: AssistantIdentity
    let providers: [PickerProvider]
    var id: String { key.hex }
    var onChange: (() -> Void)?
    var stateKnown = true
    var state: AssistantState = .idle
    var version = ""
    var generation = 0
    var scope: ChatScope
    var operations = AssistantDesk.Report()
    var legacy = RemoteView()
    var recording = false
    var accepts = true
    /// Its chat was erased from this phone.
    var erased = false
    var queries: [PickerHostQuery] = []
    var submissions: [AssistantOperation] = []
    var retries: [String] = []
    var refreshes = 0

    init(extra: Bool = false) throws {
        let main = try LinkPublicKey(hex: "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let second = try LinkPublicKey(hex: "f9308a019258c31049344f85f89d5229b531c845836f99b08601f113bce036f9")
        let assistant = extra ? second : main
        key = assistant
        computer = main
        identity = try AssistantIdentity(id: extra ? "work" : "default", generation: "first", key: assistant)
        scope = ChatScope(assistant: assistant.hex, device: "phone", wipe: 1)
        let small = try PickerModel(id: "small", label: "Small", efforts: [.none, .xhigh], defaultEffort: .none)
        let large = try PickerModel(id: "large", label: "Large", efforts: [.minimal, .max], defaultEffort: .minimal)
        let first = try PickerModel(id: "a/first", label: "First", efforts: [.providerDefault],
                                    defaultEffort: .providerDefault, host: .preset, preset: "one")
        let next = try PickerModel(id: "a/next", label: "Next", efforts: [.low, .high], defaultEffort: .high,
                                   host: .remembered)
        providers = try [
            PickerProvider(id: "chatgpt", label: "ChatGPT", model: "small", effort: .xhigh, models: [small, large]),
            PickerProvider(id: "openrouter", label: "OpenRouter", model: first.id, effort: .providerDefault,
                           models: [first, next])
        ]
        renewAccess()
        operations.picker = try snapshot()
    }

    func renewAccess(epoch: Int64 = 1) {
        var desk = AssistantDesk()
        desk.restore(AssistantJournal(owner: .init(scope: scope, pairing: epoch)))
        desk.refresh()
        operations.access = desk.report.access
    }

    func snapshot(basis: String = "a", target: AssistantIdentity? = nil,
                  change: PickerSnapshot.Change? = nil) throws -> PickerSnapshot {
        let context = try PickerBasis(computer: computer, target: target ?? identity,
                                      basis: String(repeating: basis, count: 64))
        return try PickerSnapshot(context: context, providers: providers, active: "chatgpt", change: change)
    }

    /// `nil`: the computer's answer has none.
    func finish(_ hosts: PickerHosts?) {
        operations.lookingUp = nil
        operations.hosts = hosts
        operations.hostsMissing = hosts == nil
        onChange?()
    }

    @MainActor
    func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access) async -> Bool {
        guard accepts, operations.access == access else { return false }
        switch intent {
        case .hosts(let query):
            operations.lookingUp = query
            operations.hosts = nil
            operations.hostsMissing = false
            queries.append(query)
        case .submit(let operation):
            submissions.append(operation)
            operations.pending = operation
        case .refresh:
            renewAccess()
            refreshes += 1
        case .retry(let id): retries.append(id)
        }
        onChange?()
        return true
    }

    func assistantOperations(for id: String) -> AssistantDesk.Report? { id == self.id ? operations : nil }
    var assistants: [Assistant] {
        erased ? [] : [Assistant(id: id, name: "Same", computer: "Computer", version: version, state: state,
                   unread: 0, preview: "", accent: .sage)]
    }
    func pairingID(for id: String) -> String? { state.isDisconnected ? nil : scope.device }
    func chatID(for id: String) -> String? { state.isDisconnected ? nil : ChatFront.identity(scope) }
    func composerGeneration(for id: String) -> Int { generation }
    func composer(for id: String) -> ComposerState { ComposerState(recording: recording) }
    func remote(for id: String) -> RemoteView? { legacy }
    func status(for id: String) -> StatusSnapshot { StatusSnapshot() }
    func settings(for id: String) -> AssistantSettings { AssistantSettings() }
    func providers(for id: String) -> [ProviderOption] { [] }
    func models(for id: String, providerID: String) -> [ModelOption] { [] }
    func models(for id: String, kind: ProviderKind) -> [ModelOption] { [] }
    func relays(for id: String) -> [Relay] { [] }
    func messages(for id: String) -> [ChatMessage] { [] }
    func markRead(assistantID: String) {}
    func record(_ on: Bool, for id: String) { recording = on }
    func compose(_ text: String, for id: String) {}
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
    func update(_ settings: AssistantSettings, assistantID: String) { XCTFail("Unexpected settings write") }
    func addProvider(_ request: ProviderRequest, assistantID: String, completion: @escaping (ProviderCheck) -> Void) {}
    func removeProvider(_ providerID: String, assistantID: String) {}
    func chatGPTSignInURL(assistantID: String) -> URL { URL(string: "about:blank")! }
    func finishChatGPTSignIn(assistantID: String, completion: @escaping (ProviderCheck) -> Void) {}
    func rename(assistantID: String, to name: String) {}
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? { nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? { XCTFail(); return nil }
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
    func refreshRemote(assistantID: String) {}
    func hostPicker(open: Bool, assistantID: String) { XCTFail() }
    func hostRetry(assistantID: String) { XCTFail() }
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? { nil }
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? { XCTFail(); return nil }
    var pairing: PairingWait?
    var pairingRemoved: String?
    var notice: String?
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) {}
    func cancelPairing() {}
    func dismissPairingRemoved() {}
    func forget(assistantID: String, pairing: String?) {}
    func deleteChat(assistantID: String) {}
    func dismissNotice() {}
}
