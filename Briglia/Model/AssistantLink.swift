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

@Observable
final class AppStore {
    private let link: AssistantLink
    /// True on the real link layer. Status, Stop, Settings and providers
    /// are not connected to the computer yet there (its stages S8 to S9b):
    /// the screens say so and show no sample values as if they were real.
    let isLive: Bool

    private(set) var assistants: [Assistant] = []
    var currentID: String = ""
    /// Bumped on every change from the link so derived reads refresh.
    private(set) var revision = 0
    /// The assistant the phone is connected to, as last seen.
    private var connectedID: String?
    /// (Media slice) photos and videos being prepared for the composer.
    let media = MediaQueue()
    /// (Media slice) the voice note playing, one at a time.
    let voice = VoicePlayer()
    var updateActions = UpdateActions()

    init(link: AssistantLink, isLive: Bool = false) {
        self.link = link
        self.isLive = isLive
        self.assistants = link.assistants
        self.currentID = link.assistants.first?.id ?? ""
        self.connectedID = link.assistants.first { !$0.state.isDisconnected }?.id
        observeUpdates()
        link.onChange = { [weak self] in
            guard let self else { return }
            self.assistants = self.link.assistants
            // An assistant the phone has just been connected to is the
            // one on the screen.
            let connected = self.assistants.first { !$0.state.isDisconnected }?.id
            if let connected, connected != self.connectedID { self.currentID = connected }
            self.connectedID = connected
            if !self.assistants.contains(where: { $0.id == self.currentID }) {
                self.currentID = self.assistants.first?.id ?? ""
            }
            self.revision += 1
            self.observeUpdates()
        }
    }

    private func observeUpdates() {
        guard let id = connectedID, let scope = chatKey(of: id), let remote = link.remote(for: id) else { return }
        updateActions.observe(remote, scope: scope)
    }

    var isPaired: Bool { !assistants.isEmpty }
    /// (Build 5) see `AssistantLink.stateKnown`.
    var stateKnown: Bool { _ = revision; return link.stateKnown }
    var current: Assistant? { assistants.first { $0.id == currentID } }

    var messages: [ChatMessage] { _ = revision; return link.messages(for: currentID) }
    #if DEBUG
    var demoLink: MockLink? { _ = revision; return link as? MockLink }
    #endif
    var status: StatusSnapshot { _ = revision; return link.status(for: currentID) }
    var settings: AssistantSettings {
        get { _ = revision; return link.settings(for: currentID) }
        set { link.update(newValue, assistantID: currentID) }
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
        link.addProvider(request, assistantID: currentID, completion: completion)
    }
    func removeProvider(_ id: String) { link.removeProvider(id, assistantID: currentID) }
    func chatGPTSignInURL() -> URL { link.chatGPTSignInURL(assistantID: currentID) }
    func finishChatGPTSignIn(completion: @escaping (ProviderCheck) -> Void) {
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
    var remote: RemoteView? { _ = revision; return link.remote(for: currentID) }
    /// The real link layer, paired with the assistant on the screen: Status
    /// and Settings come from the computer and change it.
    var isRemote: Bool { isLive && current.map { !$0.state.isDisconnected } == true }
    @discardableResult
    func run(_ command: PhoneCommand) -> UUID? { link.run(command, assistantID: currentID) }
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
        guard stands(target), let target else { return false }
        return target.chat == nil || target.chat == link.chatID(for: target.assistant)
    }
    @discardableResult
    func changeRoute(_ change: RouteChange.Change) -> UUID? { link.changeRoute(change, assistantID: currentID) }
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
    private(set) var localSend: LocalSend?

    func send(_ draft: Draft) {
        if !isLive || !draft.text.isEmpty { localSend = LocalSend(place: composerPlace) }
        link.send(draft, to: currentID)
    }
    /// The composer of the chat on the screen (see `AssistantLink.composer`).
    var composerText: String {
        get { _ = revision; return link.composer(for: currentID).text }
        set { link.compose(newValue, for: currentID) }
    }
    var isRecording: Bool {
        get { _ = revision; return link.composer(for: currentID).recording }
        set { link.record(newValue, for: currentID) }
    }
    func sendComposed(compressTooLarge: Bool = false) {
        let draft = composer
        if (!draft.text.isEmpty || !draft.files.isEmpty) && (compressTooLarge || !draft.fullQualityTooLarge) {
            localSend = LocalSend(place: composerPlace)
        }
        link.sendComposed(to: currentID, compressTooLarge: compressTooLarge)
    }
    /// (Media slice) the composer's "Full quality" switch.
    var composerFullQuality: Bool {
        get { _ = revision; return link.composer(for: currentID).fullQuality }
        set { link.setFullQuality(newValue, for: currentID) }
    }
    var composer: ComposerState { _ = revision; return link.composer(for: currentID) }
    /// (Media slice) the chat the composer belongs to: the assistant on the
    /// screen and the pairing's chat with it. A photo or a video prepared for
    /// one place is given to the composer only in that place.
    var composerPlace: String {
        _ = revision
        return place(of: currentID)
    }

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

    /// (Build 5) the chat of any assistant, as `composerPlace` says it for the
    /// one on the screen.
    func place(of id: String) -> String {
        _ = revision
        return id + "|" + (link.chatID(for: id) ?? "") + "|" + String(link.composerGeneration(for: id))
    }
    /// (Media slice) a prepared file reaches the composer only if the chat it
    /// was chosen in is still the one on the screen. True: it was given.
    @discardableResult
    func attachPrepared(_ file: PickedFile, place: String) -> Bool {
        guard place == composerPlace, composer.files.count < PickedFile.maximumCount else { return false }
        link.attach(file, for: currentID)
        return true
    }
    func sendRecording(_ audio: PickedFile?, compressTooLarge: Bool = false, voiceOnly: Bool = false) {
        // The demo sends a sample note. On the live link nil ends a failed recording.
        if audio != nil || !isLive { localSend = LocalSend(place: composerPlace) }
        link.sendRecording(audio, to: currentID, compressTooLarge: compressTooLarge, voiceOnly: voiceOnly)
    }

    // MARK: Where a picked or recorded file goes (Codex round 1, R2)

    /// A pick of photos or videos, or a photo being taken, begins: its
    /// result goes to the composer of the chat on the screen now, and to no
    /// other (a chat left, deleted or wiped while the picker is open).
    func beginPicking() -> String { composerPlace }

    /// One photo or video into the media queue for `origin` (from
    /// `beginPicking`), if that is still the chat on the screen, at most ten
    /// files with those being prepared. False: nothing was begun.
    @MainActor @discardableResult
    func prepare(name: String, kind: PickedFile.Kind, origin: String,
                 work: @escaping @Sendable (@escaping @Sendable (Double) -> Void) async -> Result<PickedFile, MediaRefusal>) -> Bool {
        guard origin == composerPlace, composer.files.count + media.items(in: origin).count < PickedFile.maximumCount else { return false }
        media.begin(name: name, kind: kind, place: origin, work: work) { [weak self] file, place in
            self?.attachPrepared(file, place: place)
        }
        return true
    }

    /// One recording: where it began, and which one it is.
    struct VoiceOrigin: Equatable {
        let place: String
        let id: UUID
    }
    /// The recording under way, if any.
    private(set) var voiceOrigin: VoiceOrigin?

    /// A recording begins in the chat on the screen.
    func beginRecording() -> VoiceOrigin {
        let origin = VoiceOrigin(place: composerPlace, id: UUID())
        voiceOrigin = origin
        return origin
    }

    /// The recording of `origin` is ready (encoded): it is sent only if it is
    /// still the recording under way and its chat is still the one on the
    /// screen (a note encoded after the chat changed, or after another
    /// recording began, is dropped). True: it was given to the link.
    @discardableResult
    func finishRecording(_ audio: PickedFile?, origin: VoiceOrigin, compressTooLarge: Bool = false, voiceOnly: Bool = false) -> Bool {
        guard origin == voiceOrigin, origin.place == composerPlace else { return false }
        voiceOrigin = nil
        sendRecording(audio, compressTooLarge: compressTooLarge, voiceOnly: voiceOnly)
        return true
    }

    /// (Build 5) whether the recording of `origin` is still the one under way
    /// in the chat on the screen (the view asks before it shows a question
    /// about the files that would go with it).
    func stillRecording(_ origin: VoiceOrigin) -> Bool { origin == voiceOrigin && origin.place == composerPlace }

    /// (Build 5, Codex round 3) sends the screens have begun and not handed to
    /// the link yet (a voice note being encoded after Send): the app's extra
    /// time behind waits for them.
    var sendsPreparing = 0

    /// The recording under way is cancelled.
    func cancelRecording() { voiceOrigin = nil }
    var composerFiles: [ComposerFile] { _ = revision; return link.composer(for: currentID).files }
    func attach(_ file: PickedFile) { link.attach(file, for: currentID) }
    func detach(_ fileID: UUID) { link.detach(fileID, for: currentID) }
    func choose(_ choice: Choice, in message: ChatMessage) { link.choose(choice, in: message.id, assistantID: currentID) }
    func retry(_ message: ChatMessage) {
        localSend = LocalSend(place: composerPlace)
        link.retry(message.id, assistantID: currentID)
    }
    func stop() { link.stop(assistantID: currentID) }
    func perform(_ action: AssistantAction) { link.perform(action, assistantID: currentID) }
    func rename(to name: String) { if namesAreEditable { link.rename(assistantID: currentID, to: name) } }

    // MARK: Questions on the screen

    /// What a question that is opened now is about: the assistant on the
    /// screen, and the pairing with it if there is one.
    var target: AssistantTarget? {
        guard let current else { return nil }
        return AssistantTarget(assistant: current.id, pairing: link.pairingID(for: current.id), chat: link.chatID(for: current.id))
    }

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
        guard stands(target), let target else { return false }
        // (Build 5, Codex round 2) what was shared for this chat goes with it,
        // whatever happens before the next targets are written.
        if isLive { ShareIntake.noteDeletion(of: target.assistant) }
        link.deleteChat(assistantID: target.assistant)
        return true
    }

    /// "Forget this assistant": the pairing the question was opened for.
    @discardableResult
    func forget(_ target: AssistantTarget?) -> Bool {
        guard stands(target), let target else { return false }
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
        guard stands(target), let target else { return false }
        link.rename(assistantID: target.assistant, to: name)
        return true
    }

    @discardableResult
    func stop(_ target: AssistantTarget?) -> Bool {
        if isRemote { return act(.stop, for: target) != nil }
        guard stands(target), let target else { return false }
        link.stop(assistantID: target.assistant)
        return true
    }

    @discardableResult
    func removeProvider(_ id: String, of target: AssistantTarget?) -> Bool {
        guard stands(target), let target else { return false }
        link.removeProvider(id, assistantID: target.assistant)
        return true
    }
    func select(_ assistant: Assistant) { currentID = assistant.id; link.markRead(assistantID: assistant.id) }
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) { link.pair(code: code, completion: completion) }
    var pairing: PairingWait? { _ = revision; return link.pairing }
    func cancelPairing() { link.cancelPairing() }
    var pairingRemoved: String? { _ = revision; return link.pairingRemoved }
    func dismissPairingRemoved() { link.dismissPairingRemoved() }
    /// True while the phone is connected to an assistant (one at a time
    /// on the real link layer for now).
    var hasConnection: Bool { assistants.contains { !$0.state.isDisconnected } }
    var notice: String? { _ = revision; return link.notice }
    func dismissNotice() { link.dismissNotice() }
}
