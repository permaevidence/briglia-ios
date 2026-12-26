import struct BrigliaLink.PairingOffer
import struct BrigliaLink.AssistantIdentity
import struct BrigliaLink.ComputerDirectory
import Foundation
import Observation

/// The seam between the interface and the transport.
///
/// Every view reads from `AppStore`, and `AppStore` talks only to this
/// protocol. Today the one implementation is `MockLink` (sample data in
/// memory). The real one will wrap BrigliaLink (Nostr relays, pairing keys,
/// local history) without any view changing.
protocol AssistantLink: AnyObject {
    /// Called on the main thread whenever anything below may have changed.
    var onChange: (() -> Void)? { get set }

    var assistants: [Assistant] { get }
    func messages(for assistantID: String) -> [ChatMessage]
    func status(for assistantID: String) -> StatusSnapshot
    func settings(for assistantID: String) -> AssistantSettings
    /// Providers already set up on the computer, and the models each offers.
    func providers(for assistantID: String) -> [ProviderOption]
    func models(for assistantID: String, providerID: String) -> [ModelOption]
    func models(for assistantID: String, kind: ProviderKind) -> [ModelOption]
    func relays(for assistantID: String) -> [Relay]

    /// What the user has in the composer and has not sent. The link keeps
    /// it and not a view: it is the user's text like any other, it belongs
    /// to the chat it was begun in, and it goes when that chat is erased.
    func composer(for assistantID: String) -> ComposerState
    func compose(_ text: String, for assistantID: String)
    func record(_ on: Bool, for assistantID: String)
    /// Sends the text in the composer and empties it. (Media slice)
    /// `compressTooLarge`: with "Full quality" on, an original over 50 MB
    /// goes compressed (the user said so); otherwise nothing is sent.
    func sendComposed(to assistantID: String, compressTooLarge: Bool)
    /// (Media slice) "Full quality" for the next message (files only).
    func setFullQuality(_ on: Bool, for assistantID: String)
    /// Ends the recording and sends the voice note (nil: nothing was
    /// recorded, the recording is only ended).
    ///
    /// (Build 5, owner request of 2026-12-06) with files in the composer the
    /// voice note goes with them, in one send: the files with the typed text
    /// as their caption, then the voice note. `compressTooLarge`: as
    /// `sendComposed` (the user chose "Send compressed"); `voiceOnly`: the
    /// user chose to send the voice note alone, the files staying in the
    /// composer.
    func sendRecording(_ audio: PickedFile?, to assistantID: String, compressTooLarge: Bool, voiceOnly: Bool)
    /// (Fifth slice) a file chosen to go with the next message, or taken
    /// out of it. The text and the files go together (`sendComposed`).
    func attach(_ file: PickedFile, for assistantID: String)
    func detach(_ fileID: UUID, for assistantID: String)
    /// Files that were sent and are not in the chat yet (`ComposerFile.id`).
    func filesLeaving(for assistantID: String) -> Set<UUID>

    func send(_ draft: Draft, to assistantID: String)
    func choose(_ choice: Choice, in messageID: UUID, assistantID: String)
    func retry(_ messageID: UUID, assistantID: String)
    func stop(assistantID: String)
    func perform(_ action: AssistantAction, assistantID: String)
    func update(_ settings: AssistantSettings, assistantID: String)
    /// Adding a provider: the computer checks the key or address, saves it
    /// only if it works, and answers with the result. Keys never come back.
    func addProvider(_ request: ProviderRequest, assistantID: String, completion: @escaping (ProviderCheck) -> Void)
    func removeProvider(_ providerID: String, assistantID: String)
    /// ChatGPT: always the official "Sign in with ChatGPT" route (owner
    /// decision). The computer hands out a sign-in address for the phone's
    /// browser; the app passes back the address the browser ends on.
    func chatGPTSignInURL(assistantID: String) -> URL
    func finishChatGPTSignIn(assistantID: String, completion: @escaping (ProviderCheck) -> Void)
    /// The sample data's rename (round 2: the real link layer renames nothing).
    func rename(assistantID: String, to name: String)
    func markRead(assistantID: String)

    /// The real link layer only (nil on sample data): Status and Settings as
    /// the computer reported them, and what came of the presses.
    func remote(for assistantID: String) -> RemoteView?
    /// Capture the access value with the displayed data. Always pass the
    /// same value back, including after local authentication for deletion.
    func assistantOperations(for assistantID: String) -> AssistantDesk.Report?
    @MainActor func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access) async -> Bool
    @MainActor func enrollAssistant(_ target: AssistantIdentity, using access: AssistantDesk.Access) async -> Bool
    /// The real link layer only: one of the computer's commands (its closed
    /// table: `PhoneCommand`). Nil when nothing was asked.
    @discardableResult
    func run(_ command: PhoneCommand, assistantID: String) -> UUID?
    /// The real link layer only: one route change, against the route the
    /// computer reported last.
    @discardableResult
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID?
    /// (Round 1, R2) in the chat it was chosen in, or nothing.
    @discardableResult
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID?
    /// The real link layer only: Status or Settings is on the screen; read
    /// the computer's state again.
    func refreshRemote(assistantID: String)
    /// (Host picker) the real link layer only: the Hosted by page opened or
    /// closed (its listing and its retry budget), and Try again there.
    func hostPicker(open: Bool, assistantID: String)
    func hostRetry(assistantID: String)
    /// (Round 1, R2) the identity of the chat with the assistant (the
    /// pairing and the wipe generation), for a question to be bound to; nil
    /// on sample data or when the phone is not connected to it.
    func chatID(for assistantID: String) -> String?
    /// (Media slice, Codex round 1, R2) how many times this phone deleted
    /// the chat with `assistantID` here ("Delete this chat"): a deletion
    /// changes no pairing or wipe, so the composer's place counts these too.
    func composerGeneration(for assistantID: String) -> Int
    /// (Build 5) whether `assistants` says what is so: false until the link
    /// has read its storage, and while it cannot (nothing is concluded from
    /// an empty list then: `ShareIntake`).
    var stateKnown: Bool { get }
    /// (Round 1, R2) a request asked through a question or a form: only in
    /// the chat it was opened in (`chat`), otherwise nothing. Nil when
    /// nothing was asked.
    @discardableResult
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID?
    /// The real link layer only (fourth slice): a request about providers,
    /// keys, servers or sign-in. `secret` (an API key, the address a sign-in
    /// ended on) goes to the computer with it and is kept nowhere on the
    /// phone; the caller empties its field. Nil when nothing was asked.
    ///
    /// (Round 1, R2) `chat`: the chat the page or question was opened in;
    /// nothing is asked in another one.
    @discardableResult
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID?

    /// Pairing: the code the scanner read from the computer's screen, or
    /// that the user pasted. `completion` (main thread): nil when the code
    /// was taken (the computer is being asked; `pairing` says so until it
    /// answers and the assistant appears in `assistants`), or why not.
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void)
    /// The pairing that is being made, if any.
    var pairing: PairingWait? { get }
    /// Gives up the pairing that is being made.
    func cancelPairing()
    /// The pairing that was being made was ended by the computer (this
    /// phone was removed there before the answer reached it): what the
    /// screen says in place of "connecting…", until `dismissPairingRemoved`.
    var pairingRemoved: String? { get }
    func dismissPairingRemoved()
    /// The pairing with an assistant of this moment, as something a
    /// question on the screen can be bound to; nil when the phone is not
    /// connected to it.
    func pairingID(for assistantID: String) -> String?
    /// Disconnects the phone from the assistant. What becomes of the chat
    /// is `Retention.forgetErasesChat`'s to say. `pairing`: the pairing
    /// the user meant (`pairingID` when he was asked); another pairing
    /// with that assistant, made since, is left alone.
    func forget(assistantID: String, pairing: String?)
    /// Deletes this phone's copy of the chat with the assistant.
    func deleteChat(assistantID: String)
    /// Something the user asked for and that was not done ("forget",
    /// "delete this chat"), in plain words, until `dismissNotice`.
    var notice: String? { get }
    func dismissNotice()
}

extension AssistantLink {
    func filesLeaving(for assistantID: String) -> Set<UUID> { [] }
    func assistantOperations(for assistantID: String) -> AssistantDesk.Report? { nil }
    @MainActor func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access) async -> Bool { false }
    @MainActor func enrollAssistant(_ target: AssistantIdentity, using access: AssistantDesk.Access) async -> Bool { false }
}

/// Only endpoints constructed with a real phone host can take part in
/// enrollment. Grants do not pass through the app protocol.
protocol AssistantEnrollmentEndpoint: AssistantLink {
    var slot: LinkSlot { get }
    @MainActor var enrollmentFront: ChatFront? { get }
}

@Observable
final class AppStore {
    private let link: AssistantLink
    let isLive: Bool
    private let sessions: ChatSessions
    private(set) var assistants: [Assistant] = []
    private(set) var currentID = ""
    /// Bumped on every change from the link so derived reads refresh.
    private(set) var revision = 0

    /// A delayed navigation may complete only until the next intentional
    /// selection, even if the user taps the same row or goes A → B → A.
    struct SelectionIntent: Equatable {
        fileprivate let id = UUID()
    }
    private(set) var selection = SelectionIntent()
    @ObservationIgnored private(set) var lastNavigation: ContinuousClock.Instant?
    // A scanner starts an intent of its own before submitting the offer.
    // Only an actual chat selection supersedes the presenting chat.
    private(set) var lastChatSelection: SelectionIntent?
    var aiRequests: [String: AIChoiceRequest] = [:]
    let scannerConsent: ScannerConsent?
    var scannerRouter: AssistantLinkRouter? { link as? AssistantLinkRouter }
    private struct Connection {
        let intent: SelectionIntent
        let assistant: String
        var accepted = false
        var waiting = false
        var candidate: AssistantTarget?
    }
    private var connection: Connection?
    private var cancellation: String?
    let updateDefaults: UserDefaults
    /// What the app knows again after iOS ended it: the chat that was open
    /// last, and what was not read yet (`ChatSessions`). Nil: nothing.
    private let memory: UserDefaults?
    private static let openKey = "openChat"
    @ObservationIgnored private var faces: KeptFaces
    /// The chat to go back to when the app starts, as soon as the phone
    /// knows it: within a few seconds, and only until another is chosen.
    @ObservationIgnored private var returning: (id: String, until: ContinuousClock.Instant)?
    /// (Media slice) photos and videos being prepared for the composer.
    let media = MediaQueue()
    /// (Media slice) the voice note playing, one at a time.
    let voice = VoicePlayer()
    var updateActions = UpdateActions()
    /// After every change from the link (`NotificationTap`).
    @ObservationIgnored var onReload: (() -> Void)?

    convenience init(link: AssistantLink, isLive: Bool = false, scannerConsent: ScannerConsent? = nil,
                     memory: UserDefaults? = nil) {
        self.init(link: link, isLive: isLive, updateDefaults: .standard, scannerConsent: scannerConsent, memory: memory)
    }

    init(link: AssistantLink, isLive: Bool, updateDefaults: UserDefaults, scannerConsent: ScannerConsent? = nil,
         memory: UserDefaults? = nil) {
        self.link = link
        self.scannerConsent = scannerConsent
        self.isLive = isLive
        self.updateDefaults = updateDefaults
        self.memory = memory
        faces = KeptFaces(memory)
        sessions = ChatSessions(link, defaults: memory)
        returning = memory?.string(forKey: Self.openKey).map { ($0, ContinuousClock().now + .seconds(5)) }
        reload()
        link.onChange = { [weak self] in self?.reload() }
    }

    private func reload() {
        let wasConnected = current?.state.isDisconnected == false
        assistants = sessions.rows(selected: currentID)
        let lists = pairedComputers
        faces.note(lists, rows: assistants, complete: link.stateKnown)
        for index in assistants.indices { faces.apply(to: &assistants[index], lists: lists) }
        // The demo's Forget flow switches to its other example. Real
        // conversations stay selected when they become read-only.
        let demoForgotCurrent = !isLive && link is MockLink && wasConnected && current?.state.isDisconnected == true
        if current == nil || demoForgotCurrent {
            currentID = assistants.first(where: { !$0.state.isDisconnected })?.id ?? assistants.first?.id ?? ""
        }
        comeBack()
        revision += 1
        let targets = assistants.compactMap(\.chatTarget)
        updateActions.retain(targets)
        let places = Set(targets.compactMap(\.place))
        aiRequests = aiRequests.filter { places.contains($0.key) }
        localSends = localSends.filter { places.contains($0.key) }
        if let voiceOrigin, sessions.active(place: voiceOrigin.place) == nil {
            self.voiceOrigin = nil
            reportCancellation()
        }
        for row in assistants where !row.state.isDisconnected {
            guard let scope = sessions.updateScope(for: row.id), row.chatTarget?.chat != nil,
                  let remote = link.remote(for: row.id) else { continue }
            updateActions.observe(remote, scope: scope, defaults: updateDefaults, owner: row.chatTarget)
        }
        reconcileConnection()
        scannerConsent?.active?.reconcile()
        onReload?()
    }

    /// Not a selection of the user: a tapped alert or a shared file still
    /// opens its own chat.
    private func comeBack() {
        guard let last = returning else { return }
        let row = assistants.first { $0.id == last.id }
        // Not there: erased, or not read from the phone's storage yet.
        guard row != nil || link.stateKnown else { return }
        returning = nil
        guard let row, row.id != currentID, ContinuousClock().now < last.until else { return }
        sessions.leave(currentID)
        currentID = row.id
        // Of several chats that are only kept, the phone reads the one that
        // is looked at.
        if row.state.isDisconnected { link.markRead(assistantID: row.id) }
    }

    // MARK: Selection
    // Supply the router via init(link:isLive:). Its background enrollments,
    // reports and reconnects only call reload(). The sidebar uses select(_:)
    // on a published row, or selectChat(_:) with a captured target.
    // Shares must first match their durable chatKey and deletion token.
    // Deep links and notification taps must resolve an authenticated ID
    // and verify their chat before capturing. Never fall back to currentID
    // or a display name. Passive deliveries do not request selection.

    func captureChat(_ id: String) -> AssistantTarget? {
        _ = revision
        return sessions.capture(id)
    }

    func beginSelection() -> SelectionIntent {
        lastNavigation = ContinuousClock().now
        scannerConsent?.active?.withdraw()
        connection = nil
        selection = SelectionIntent()
        return selection
    }

    /// Keep the intent from the user's gesture across any asynchronous
    /// lookup. A stale, missing or foreign target never marks a chat read.
    @discardableResult
    func selectChat(_ target: AssistantTarget?, ifUnchanged intent: SelectionIntent? = nil, alert: Bool = false) -> Bool {
        guard let target, intent == nil || intent == selection,
              captureChat(target.assistant) == target else { return false }
        lastChatSelection = beginSelection()
        if currentID != target.assistant {
            // The user has seen the chat he goes away from. The one that only
            // stood here when he tapped an alert of another: perhaps not.
            if !alert { sessions.read(currentID) }
            sessions.leave(currentID)
            currentID = target.assistant
        }
        returning = nil
        memory?.set(currentID, forKey: Self.openKey)
        return markRead(target)
    }

    func select(_ assistant: Assistant) {
        selectChat(assistant.chatTarget ?? captureChat(assistant.id))
    }

    @discardableResult
    func markRead(_ target: AssistantTarget?) -> Bool {
        guard let target, target == self.target,
              let index = assistants.firstIndex(where: { $0.id == target.assistant }) else { return false }
        sessions.read(target.assistant)
        if assistants[index].unread != 0 { assistants[index].unread = 0 }
        link.markRead(assistantID: target.assistant)
        return true
    }

    var updateScope: String {
        _ = revision
        return sessions.updateScope(for: currentID) ?? currentID
    }

    var isPaired: Bool { !assistants.isEmpty }
    /// (Build 5) see `AssistantLink.stateKnown`.
    var stateKnown: Bool { _ = revision; return link.stateKnown }
    var current: Assistant? { assistants.first { $0.id == currentID } }

    var messages: [ChatMessage] {
        guard let target else { return [] }
        return link.messages(for: target.assistant).map {
            var row = $0
            row.chatTarget = target
            return row
        }
    }
    #if DEBUG
    var demoLink: MockLink? { _ = revision; return link as? MockLink }
    #endif
    var status: StatusSnapshot { _ = revision; return link.status(for: currentID) }
    var settings: AssistantSettings {
        get { _ = revision; return link.settings(for: currentID) }
        set { if sessions.active(target) { link.update(newValue, assistantID: currentID) } }
    }
    var providers: [ProviderOption] { _ = revision; return link.providers(for: currentID) }
    /// Models of the provider in use.
    var models: [ModelOption] { _ = revision; return link.models(for: currentID, providerID: settings.providerID) }
    func models(of kind: ProviderKind) -> [ModelOption] { link.models(for: currentID, kind: kind) }
    func models(ofProvider id: String) -> [ModelOption] { link.models(for: currentID, providerID: id) }
    var currentProvider: ProviderOption? { providers.first { $0.id == settings.providerID } }
    var currentModelName: String { models.first { $0.id == settings.modelID }?.name ?? settings.modelID }
    /// True while a model or provider change waits for the current task to end.
    var changeIsWaiting: Bool { !status.pendingChanges.isEmpty }

    func addProvider(_ request: ProviderRequest, completion: @escaping (ProviderCheck) -> Void) {
        guard sessions.active(target) else { completion(.failed(L("This chat is no longer available."))); return }
        link.addProvider(request, assistantID: currentID, completion: completion)
    }
    func removeProvider(_ id: String) {
        if sessions.active(target) { link.removeProvider(id, assistantID: currentID) }
    }
    func chatGPTSignInURL() -> URL { link.chatGPTSignInURL(assistantID: currentID) }
    func finishChatGPTSignIn(completion: @escaping (ProviderCheck) -> Void) {
        guard sessions.active(target) else { completion(.failed(L("This chat is no longer available."))); return }
        link.finishChatGPTSignIn(assistantID: currentID, completion: completion)
    }
    /// Switch provider; the model follows to that provider's first choice.
    func use(provider: ProviderOption, modelID: String? = nil) {
        if isRemote {
            // The computer chooses the model that goes with the provider
            // (its own rules); one change per request.
            changeRoute(provider.kind == .server ? .server(provider.id) : .provider(provider.id))
            return
        }
        var updated = settings
        updated.providerID = provider.id
        updated.modelID = modelID ?? link.models(for: currentID, providerID: provider.id).first?.id ?? updated.modelID
        settings = updated
    }
    var relays: [Relay] { _ = revision; return link.relays(for: currentID) }

    /// The real link layer: what the computer reported (nil on sample data).
    var remote: RemoteView? { sessions.active(target) ? link.remote(for: currentID) : nil }
    /// The real link layer, paired with the assistant on the screen: Status
    /// and Settings come from the computer and change it.
    var isRemote: Bool { isLive && current.map { !$0.state.isDisconnected } == true }
    @discardableResult
    func run(_ command: PhoneCommand) -> UUID? {
        sessions.active(target) ? link.run(command, assistantID: currentID) : nil
    }
    /// A command asked for the assistant a question was opened for, and no
    /// other; (round 1, R2) in the chat it was opened in, and no other.
    @discardableResult
    func run(_ command: PhoneCommand, for target: AssistantTarget?) -> UUID? {
        act(.command(command), for: target)
    }

    @discardableResult
    func changeRoute(_ change: RouteChange.Change, for target: AssistantTarget?) -> UUID? {
        guard isRemote, let target, standsInChat(target) else { return nil }
        // `expect` is built from the document of that chat (LiveLink).
        return link.changeRoute(change, assistantID: target.assistant, chat: target.chat)
    }

    @discardableResult
    func act(_ ask: RemoteDesk.Ask, for target: AssistantTarget?) -> UUID? {
        guard let target, standsInChat(target) else { return nil }
        return link.act(ask, assistantID: target.assistant, chat: target.chat)
    }

    /// (Round 1, R2) a question stands for a request to the computer only
    /// while the chat it was opened in is still the chat on the screen.
    func standsInChat(_ target: AssistantTarget?) -> Bool {
        target == self.target && sessions.active(target)
    }

    func aiReport(for target: AssistantTarget) -> AssistantDesk.Report? {
        _ = revision
        guard isLive, sessions.active(target), let report = link.assistantOperations(for: target.assistant)?.displayed,
              let access = report.access, access.owner.pairing > 0, access.assistant == target.assistant,
              access.owner.scope.device == target.pairing,
              ChatFront.identity(access.owner.scope) == target.chat else { return nil }
        return report
    }

    /// The last list this chat's computer sent, also while it can't be asked.
    /// Only for names: `aiReport` says what the computer allows now.
    func lastList(for target: AssistantTarget) -> ComputerDirectory? {
        _ = revision
        guard isLive, sessions.active(target), let list = link.assistantOperations(for: target.assistant)?.known,
              list.computer.hex == target.assistant else { return nil }
        return list
    }

    /// What was saved with this chat's pairing: its number, and which
    /// assistant of which computer it is with. Known also while the computer
    /// can't be asked. Nil: not read yet.
    func saved(for target: AssistantTarget) -> (pairing: Int64, computer: String?, identity: AssistantIdentity?)? {
        _ = revision
        guard isLive, sessions.active(target), let report = link.assistantOperations(for: target.assistant),
              let owner = report.owner, owner.scope.assistant == target.assistant,
              owner.scope.device == target.pairing, ChatFront.identity(owner.scope) == target.chat else { return nil }
        return (owner.pairing, report.computer?.hex, report.identity)
    }

    @MainActor
    func sendAIIntent(_ intent: AssistantDesk.Intent, from context: AIChoiceContext) async -> Bool {
        guard !Task.isCancelled, context.permits(intent, in: self) else { return false }
        return await link.assistantIntent(intent, using: context.access)
    }

    @discardableResult
    func changeRoute(_ change: RouteChange.Change) -> UUID? {
        sessions.active(target) ? link.changeRoute(change, assistantID: currentID) : nil
    }
    func refreshRemote() { link.refreshRemote(assistantID: currentID) }
    func hostPicker(open: Bool) { link.hostPicker(open: open, assistantID: currentID) }
    func hostRetry() { link.hostRetry(assistantID: currentID) }
    /// (Fourth slice) see `AssistantLink.provider`.
    /// A provider request from a page or a question: for the assistant and
    /// (round 1, R2) in the chat it was opened for (`target`), or nowhere.
    @discardableResult
    func provider(_ ask: ProviderAsk, secret: String? = nil, for target: AssistantTarget?) -> UUID? {
        guard let target, standsInChat(target) else { return nil }
        return link.provider(ask, secret: secret, assistantID: target.assistant, chat: target.chat)
    }

    // Mirrored messages also have sender .user. Only a send initiated here
    // should take a reader to the end, even if delivery comes much later.
    struct LocalSend: Equatable {
        let place: String
        let id = UUID()
    }
    private var localSends: [String: LocalSend] = [:]
    var localSend: LocalSend? { localSends[composerPlace] }

    private func signalSend(_ target: AssistantTarget) {
        guard let place = target.place else { return }
        localSends[place] = LocalSend(place: place)
    }

    func send(_ draft: Draft) { send(draft, to: target) }

    @discardableResult
    func send(_ draft: Draft, to target: AssistantTarget?) -> Bool {
        guard let target, sessions.active(target) else { reportCancellation(); return false }
        if !isLive || !draft.text.isEmpty { signalSend(target) }
        link.send(draft, to: target.assistant)
        return true
    }

    var composerText: String {
        get { composer.text }
        set { compose(newValue, for: target) }
    }
    func compose(_ text: String, for target: AssistantTarget?) {
        guard let target, sessions.active(target) else { return }
        link.compose(text, for: target.assistant)
    }
    var isRecording: Bool {
        get { composer.recording }
        set {
            guard sessions.active(target) else { return }
            link.record(newValue, for: currentID)
        }
    }

    func sendComposed(compressTooLarge: Bool = false) {
        sendComposed(for: target, compressTooLarge: compressTooLarge)
    }

    /// Keep a confirmation bound to the exact draft it described too.
    @discardableResult
    func sendComposed(for target: AssistantTarget?, compressTooLarge: Bool = false,
                      expected: ComposerState? = nil) -> Bool {
        guard let target, let draft = composer(for: target), expected == nil || draft == expected else {
            reportCancellation()
            return false
        }
        if (!draft.text.isEmpty || !draft.files.isEmpty) && (compressTooLarge || !draft.fullQualityTooLarge) {
            signalSend(target)
        }
        link.sendComposed(to: target.assistant, compressTooLarge: compressTooLarge)
        return true
    }

    var composerFullQuality: Bool {
        get { composer.fullQuality }
        set { setFullQuality(newValue, for: target) }
    }
    func setFullQuality(_ on: Bool, for target: AssistantTarget?) {
        guard let target, sessions.active(target) else { return }
        link.setFullQuality(on, for: target.assistant)
    }
    func composer(for target: AssistantTarget?) -> ComposerState? {
        _ = revision
        guard let target, sessions.active(target) else { return nil }
        return link.composer(for: target.assistant)
    }
    var composer: ComposerState { composer(for: target) ?? ComposerState() }
    var composerPlace: String { place(of: currentID) }

    /// (Build 5, Codex round 1, finding 1) the chat of an assistant as it
    /// outlives a restart (`ShareIntake`'s targets): the assistant and the
    /// pairing's chat, without the count of local deletions (memory only: it
    /// starts again at 0 at every launch). Nil while the chat is not known.
    func chatKey(of id: String) -> String? {
        _ = revision
        return link.chatID(for: id).map { id + "|" + $0 }
    }

    /// (Build 5) the count of local deletions of an assistant's chat in this run.
    func deletions(of id: String) -> Int {
        _ = revision
        return link.composerGeneration(for: id)
    }

    /// In-process only. Never parse this value or substitute chatKey for it.
    func place(of id: String) -> String { captureChat(id)?.place ?? "" }

    /// A picker, camera or document importer captures this before presenting.
    func beginPicking() -> String { composerPlace }

    @discardableResult
    func attachPrepared(_ file: PickedFile, place: String) -> Bool {
        guard let owner = sessions.active(place: place) else { reportCancellation(); return false }
        guard link.composer(for: owner.assistant).files.count < PickedFile.maximumCount else {
            cancellation = L("Only 10 files can go in one message. Some of what you shared was not added.")
            return false
        }
        link.attach(file, for: owner.assistant)
        return true
    }

    @MainActor @discardableResult
    func prepare(name: String, kind: PickedFile.Kind, origin: String,
                 work: @escaping @Sendable (@escaping @Sendable (Double) -> Void) async -> Result<PickedFile, MediaRefusal>) -> Bool {
        guard let owner = sessions.active(place: origin) else { reportCancellation(); return false }
        let count = link.composer(for: owner.assistant).files.count + media.items(in: origin).count
        guard count < PickedFile.maximumCount else { return false }
        media.begin(name: name, kind: kind, place: origin, work: work) { [weak self] file, place in
            self?.attachPrepared(file, place: place)
        }
        return true
    }

    @MainActor
    func cancelInvalidMedia() {
        for item in media.items where sessions.active(place: item.place) == nil {
            media.cancel(item.id)
            reportCancellation()
        }
    }

    /// One microphone. Capture the route before permission or encoding
    /// suspends. A later recording always has a distinct ID.
    struct VoiceOrigin: Equatable {
        let place: String
        let id: UUID
    }
    private(set) var voiceOrigin: VoiceOrigin?

    func beginRecording() -> VoiceOrigin {
        cancelRecording()
        let origin = VoiceOrigin(place: composerPlace, id: UUID())
        if sessions.active(target) { voiceOrigin = origin }
        return origin
    }

    func recordingOwner(_ origin: VoiceOrigin) -> AssistantTarget? {
        guard origin == voiceOrigin else { return nil }
        return sessions.active(place: origin.place)
    }

    /// Only the visible recorder may control the microphone or idle timer.
    func stillRecording(_ origin: VoiceOrigin) -> Bool {
        recordingOwner(origin) != nil && origin.place == composerPlace
    }

    /// Once Send was pressed, encoding can finish with another chat visible.
    @discardableResult
    func finishRecording(_ audio: PickedFile?, origin: VoiceOrigin, compressTooLarge: Bool = false, voiceOnly: Bool = false) -> Bool {
        guard origin == voiceOrigin else { return false }
        guard let owner = recordingOwner(origin) else {
            voiceOrigin = nil
            reportCancellation()
            return false
        }
        voiceOrigin = nil
        sendRecording(audio, to: owner, compressTooLarge: compressTooLarge, voiceOnly: voiceOnly)
        return true
    }

    func sendRecording(_ audio: PickedFile?, compressTooLarge: Bool = false, voiceOnly: Bool = false) {
        // Legacy synchronous entry point. With several hosts the encoder
        // must supply its own origin via finishRecording(_:origin:).
        guard !(link is AssistantLinkRouter) else { reportCancellation(); return }
        guard let target, sessions.active(target) else { return }
        sendRecording(audio, to: target, compressTooLarge: compressTooLarge, voiceOnly: voiceOnly)
    }

    private func sendRecording(_ audio: PickedFile?, to owner: AssistantTarget, compressTooLarge: Bool, voiceOnly: Bool) {
        if audio != nil || !isLive { signalSend(owner) }
        link.sendRecording(audio, to: owner.assistant, compressTooLarge: compressTooLarge, voiceOnly: voiceOnly)
    }

    /// The chat of a running recording was left: the voice note waits in that
    /// chat's composer, also after a restart, and goes when the user sends it.
    @MainActor
    func keepRecording(_ audio: PickedFile?, origin: VoiceOrigin) {
        guard origin == voiceOrigin else { return }
        let owner = recordingOwner(origin)
        cancelRecording()
        guard let owner else { reportCancellation(); return }
        guard let audio else { cancellation = L("The voice note could not be recorded."); return }
        ShareIntake.keep(audio, for: owner, store: self, root: SharedStaging.root())
        // With ten files there already, it is shown once there is room.
        if link.composer(for: owner.assistant).files.count < PickedFile.maximumCount {
            link.attach(audio, for: owner.assistant)
        }
    }

    /// Without a connection a voice note can come back to the composer. Unlike
    /// a photo it can't be chosen again, so it's also kept for a restart until
    /// the chat has it.
    @MainActor
    func keepWhileOffline(_ audio: PickedFile?, origin: VoiceOrigin) {
        guard let audio, let owner = recordingOwner(origin),
              let state = assistants.first(where: { $0.id == owner.assistant })?.state, state.isOffline || state == .connecting else { return }
        ShareIntake.keep(audio, for: owner, store: self, root: SharedStaging.root())
    }

    /// Background flush waits for every send already in preparation.
    var sendsPreparing = 0

    func cancelRecording() {
        guard let origin = voiceOrigin else { return }
        let owner = recordingOwner(origin)
        voiceOrigin = nil
        if let owner, link.composer(for: owner.assistant).recording {
            link.record(false, for: owner.assistant)
        }
    }

    var composerFiles: [ComposerFile] { composer.files }
    func attach(_ file: PickedFile) { attachPrepared(file, place: composerPlace) }
    func detach(_ fileID: UUID) { detach(fileID, for: target) }
    func detach(_ fileID: UUID, for target: AssistantTarget?) {
        guard let target, sessions.active(target) else { return }
        link.detach(fileID, for: target.assistant)
        // A kept voice note that was taken out is not offered again.
        ShareIntake.release(fileID, root: SharedStaging.root())
    }
    var filesLeaving: Set<UUID> { target.map { link.filesLeaving(for: $0.assistant) } ?? [] }
    func choose(_ choice: Choice, in message: ChatMessage) {
        guard let owner = message.chatTarget, sessions.active(owner) else { return }
        link.choose(choice, in: message.id, assistantID: owner.assistant)
    }
    func retry(_ message: ChatMessage) {
        guard message.canRetry, let owner = message.chatTarget, sessions.active(owner) else {
            reportCancellation()
            return
        }
        signalSend(owner)
        link.retry(message.id, assistantID: owner.assistant)
    }
    func stop() { if sessions.active(target) { link.stop(assistantID: currentID) } }
    func perform(_ action: AssistantAction) {
        if sessions.active(target) { link.perform(action, assistantID: currentID) }
    }
    func rename(to name: String) { rename(target, to: name) }

    // MARK: Questions on the screen

    /// What a question that is opened now is about: the assistant on the
    /// screen, and the pairing with it if there is one.
    var target: AssistantTarget? { captureChat(currentID) }

    /// Whether a question still stands: the assistant it was opened for
    /// is still there and is still the one on the screen. A question
    /// that does not stand is closed, and its answer does nothing: the
    /// answer to "Delete this chat?" never reaches the chat of whatever
    /// assistant took the place of the one it was asked about.
    func stands(_ target: AssistantTarget?) -> Bool {
        guard let target else { return false }
        return target.assistant == currentID && assistants.contains { $0.id == target.assistant }
    }

    /// "Delete this chat": the chat of the assistant the question was
    /// opened for, and no other. True: the link was asked.
    @discardableResult
    func deleteChat(_ target: AssistantTarget?) -> Bool {
        guard let target, target == self.target else { return false }
        // (Build 5, Codex round 2) what was shared for this chat goes with it,
        // whatever happens before the next targets are written.
        if isLive { ShareIntake.noteDeletion(of: target.assistant) }
        link.deleteChat(assistantID: target.assistant)
        return true
    }

    /// "Forget this assistant": the pairing the question was opened for.
    @discardableResult
    func forget(_ target: AssistantTarget?) -> Bool {
        guard standsInChat(target), let target else { return false }
        link.forget(assistantID: target.assistant, pairing: target.pairing)
        return true
    }

    /// (Round 2, RR1 and RR4; the owner's decision) the assistant's name and
    /// "Your name" are the computer's and read-only on the phone with the
    /// real link layer ("change it on the computer"); the sample data's are
    /// editable.
    var namesAreEditable: Bool { !isLive }

    @discardableResult
    func rename(_ target: AssistantTarget?, to name: String) -> Bool {
        // (Round 2) nothing is asked of the real link layer.
        guard namesAreEditable else { return false }
        guard standsInChat(target), let target else { return false }
        link.rename(assistantID: target.assistant, to: name)
        return true
    }

    @discardableResult
    func stop(_ target: AssistantTarget?) -> Bool {
        if isRemote { return act(.stop, for: target) != nil }
        guard standsInChat(target), let target else { return false }
        link.stop(assistantID: target.assistant)
        return true
    }

    @discardableResult
    func removeProvider(_ id: String, of target: AssistantTarget?) -> Bool {
        guard standsInChat(target), let target else { return false }
        link.removeProvider(id, assistantID: target.assistant)
        return true
    }
    /// Only intentional scanner requests enter here. A nil completion
    /// admits a request, it does not identify a successful connection.
    /// Keep only the public key from the offer while waiting for both.
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) {
        // The installed app accepts only a reviewed scanner transaction.
        // A stray legacy call must not even supersede an active selection.
        guard scannerConsent == nil else { completion(.withdrawn); return }
        let intent = beginSelection()
        if let offer = try? PairingOffer(payload: code.trimmingCharacters(in: .whitespacesAndNewlines)),
           !sessions.active(captureChat(offer.assistant.hex)) {
            connection = Connection(intent: intent, assistant: offer.assistant.hex)
        }
        link.pair(code: code) { [weak self] problem in
            if let self, self.connection?.intent == intent {
                if problem == nil {
                    self.connection?.accepted = true
                    self.reconcileConnection()
                } else {
                    self.connection = nil
                }
            }
            completion(problem)
        }
    }

    private func reconcileConnection() {
        guard var pending = connection, pending.intent == selection else { return }
        let candidate = captureChat(pending.assistant)
        if let candidate, sessions.active(candidate) {
            guard pending.candidate == nil || pending.candidate == candidate else {
                connection = nil
                return
            }
            pending.candidate = candidate
            if pending.accepted {
                selectChat(candidate, ifUnchanged: pending.intent)
                return
            }
        } else if pending.candidate != nil || link.pairingRemoved != nil || (pending.waiting && link.pairing == nil) {
            connection = nil
            return
        } else if link.pairing != nil {
            pending.waiting = true
        }
        connection = pending
    }

    var pairing: PairingWait? { _ = revision; return link.pairing }
    func cancelPairing() {
        if let scannerConsent {
            scannerConsent.active?.withdraw()
            return
        }
        connection = nil
        link.cancelPairing()
    }
    var pairingRemoved: String? { _ = revision; return link.pairingRemoved }
    func dismissPairingRemoved() { link.dismissPairingRemoved() }
    var hasConnection: Bool { assistants.contains { !$0.state.isDisconnected } }

    func reportCancellation() {
        cancellation = L("The chat on the screen changed, so nothing was done. Try again.")
    }
    var notice: String? { _ = revision; return cancellation ?? link.notice }
    func dismissNotice() {
        if cancellation != nil { cancellation = nil } else { link.dismissNotice() }
    }
    /// The chat `notice` is about, when it can't be opened: it can be tried
    /// again or given up.
    var unreadableChat: LinkSlot? { _ = revision; return cancellation == nil ? scannerRouter?.unreadableChat : nil }
}
