import BrigliaLink
import Foundation
import os

/// Something of the interface's thread that travels through the host's
/// queue and is used only back on the interface's thread.
private final class OnInterfaceThread<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// The real implementation of the seam between the interface and the
/// transport: `AssistantLink` (the interface's protocol) on top of
/// `ChatFront` and `PhoneHost` (BrigliaLink, the relays, the Keychain and
/// the chat on the phone).
///
/// It only translates: what is held, for which chat, and what a mark under
/// a text may claim are `ChatFront`'s (which has no interface type in it
/// and is tested with the link layer).
///
/// **What is wired in this build:** pairing with the code the computer
/// shows (scanned or pasted), the chat (text both ways, delivery states,
/// history across restarts), the chats the phone keeps of pairings that
/// ended (read-only; a text that was not sent can be sent again by a tap
/// when the phone is paired with that assistant again), the connection's
/// state, "Forget this assistant" and "Delete this chat", and (the third
/// slice; the computer's stages S7 and S8) Status, Stop and Settings: the
/// computer's `state` document, its closed table of commands, route
/// changes, Restart, Update and the memory backup. **What is not yet**
/// (the computer's stages S9a to S11, the app's slices 4 and 5): adding
/// providers and keys, sign-in, files, voice notes, notifications. Those
/// calls do nothing here; the interface says so.
///
/// The app shows only what was sent through the app and the assistant's
/// answers to it (owner decision); nothing else ever reaches `PhoneHost`.
final class LiveLink: AssistantEnrollmentEndpoint, ComputerRemovalEndpoint {
    var onChange: (() -> Void)?

    private let front: ChatFront
    /// (Fifth slice) where kept files are.
    private let vault: any FileVault
    private var offlineSince = Date()
    private var wasOnline = false
    /// (Media slice, the owner's request of 2026-11-29) "Connecting…" while
    /// the phone reconnects (`ConnectionGrace`), and the one scheduled look
    /// at the grace's end (replaced by every change; it only asks the
    /// screens to read the state again).
    private var grace = ConnectionGrace()
    private let graceLook = GraceLook()
    /// The name shown on this phone, and the chat it was given in. It is
    /// something the user typed, like a text: it goes with its chat (a
    /// wipe, a removal, a new pairing, also with the same assistant).
    private var displayName: (scope: ChatScope, name: String)?
    /// The pairing attempts of the screen that is making one (every code
    /// that was handed over and is not a pairing yet): `cancelPairing`
    /// revokes them, whether or not the host has got to their codes yet.
    private var attempts: [PairingTicket] = []
    var scannerConsent: ScannerConsent?
    private static let log = Logger(subsystem: "com.permaevidence.briglia", category: "link")
    /// (Push slice) where `PushCenter` hands the push address of this phone
    /// (nil when the laboratory's made-up token is in use). (Codex round 1,
    /// R1) private: nothing outside this file can call it; the app's entry
    /// point only asks for it to be attached (`attachPushService`).
    private var pushSink: PushAddressSink?

    let slot: LinkSlot
    let catalogAvailable: Bool

    /// A standalone host always opens slot zero.
    convenience init(deviceName: String) {
        let stores: LinkStores
        do {
            stores = try LinkSlotFactory.application().openLegacy()
            if !stores.catalogAvailable { LiveLink.log.error("the link catalog is unavailable") }
        } catch {
            LiveLink.log.error("the link's directory cannot be prepared")
            stores = .unavailable()
        }
        self.init(deviceName: deviceName, stores: stores)
    }

    /// The router retries a failed open. Use the actual stores from that
    /// open, without a second attempt that could substitute a dummy host.
    @MainActor
    static func openLegacy(deviceName: String) throws -> LiveLink {
        try LiveLink(deviceName: deviceName, stores: LinkSlotFactory.application().openLegacy())
    }

    /// A single running host per additional slot. The coordinator keeps
    /// using the same front when switching chats.
    @MainActor private static let running = AdditionalLinkCache<LiveLink>()
    @MainActor private var closing: Bool {
        slot != .legacy && !Self.running.isOpen(self, in: slot)
    }

    @MainActor
    static func openAdditional(_ slot: LinkSlot, deviceName: String) throws -> LiveLink {
        try running.open(slot) {
            try LiveLink(deviceName: deviceName, stores: LinkSlotFactory.application().open(slot))
        }
    }

    /// Stop without forgetting. A new host may start only after the old
    /// one has finished its queue and stopped writing.
    @MainActor
    func close() async -> Bool {
        func stop() async -> Bool {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                front.onHost { host in
                    let result = await host.stopForReopen()
                    continuation.resume(returning: result)
                }
            }
        }
        guard slot != .legacy else { return await stop() }
        let stopped = await Self.running.close(self, in: slot, stop: stop)
        if !stopped, Self.running.isOpen(self, in: slot) { onChange?() }
        return stopped
    }

    private init(deviceName: String, stores opened: LinkStores) {
        slot = opened.slot
        catalogAvailable = opened.catalogAvailable
        var stores = opened
        var configuration = PhoneHost.Configuration()
        configuration.pushRoutes = .application
        configuration.assistantDiscovery = true
        configuration.deviceName = deviceName
        // (Fifth slice) files: production (https only, the default hosts, the
        // app's container) unless the laboratory says otherwise below.
        var fileConfiguration = FileConfiguration(blossom: .production, hosts: BlossomClient.defaultHosts,
                                                  vault: opened.vault, ledger: opened.ledger)
        #if DEBUG
        // Test only (the `-labFiles loopback` launch argument, the
        // laboratory): the loopback seam, no file host at all (the
        // laboratory's computer has none either: files go through the relays),
        // and the network guard on.
        if UserDefaults.standard.string(forKey: "labFiles") == "loopback" {
            stores.loopbackFiles = true
            fileConfiguration = FileConfiguration(blossom: .loopback, hosts: [], vault: fileConfiguration.vault)
            BlobHTTP.networkGuard = true
        }
        #endif
        configuration.files = fileConfiguration
        self.vault = fileConfiguration.vault
        // (Push slice) the push address comes from `PushCenter` through
        // `pushSink` (Apple's token, the Worker's capability), set later.
        // Test only (the `-labPush <token>` launch argument, the laboratory):
        // a made-up one at the start instead, registered with the computer so
        // that its side can be seen to take it; the real path is then not
        // attached. (Codex round 1, R2) in a debug build for the simulator
        // only: a debug build for a device has no way in for a token.
        var madeUpToken = false
        #if DEBUG && targetEnvironment(simulator)
        if let token = UserDefaults.standard.string(forKey: "labPush"), !token.isEmpty {
            configuration.pushToken = .laboratory(token)
            madeUpToken = true
        }
        #endif
        #if DEBUG
        // Test only (the `-labLogControl …` launch argument, the laboratory's
        // leak canary): one line its log scan must find, so that a scan
        // that finds nothing is known to have looked at the app's lines.
        if let control = UserDefaults.standard.string(forKey: "labLogControl") {
            LiveLink.log.notice("lab log control \(control, privacy: .public)")
        }
        // Test only (the `-labFault …` launch argument): see `LabFaultChatStore`
        // and `LabFaultLinkStorage`.
        switch UserDefaults.standard.string(forKey: "labFault") {
        case "chat"?: stores.chat = LabFaultChatStore(inner: stores.chat, mode: .refuses)
        case "chat-unknown"?: stores.chat = LabFaultChatStore(inner: stores.chat, mode: .writesAndFails)
        case "link-unknown"?: stores.storage = LabFaultLinkStorage(inner: stores.storage)
        default: break
        }
        #endif
        front = ChatFront { report in
            stores.host(configuration: configuration, factory: URLSessionRelaySocketFactory(), report: report)
        }
        // (Push slice) the one way a real push address reaches the host.
        if !madeUpToken { pushSink = .toHost(of: front) }
        front.onProblem = { text in LiveLink.log.error("\(text, privacy: .public)") }
        front.onChange = { [weak self] in self?.changed() }
        // A kept voice note stays staged until the chat has it; one that was
        // not taken is offered again.
        front.onFilesAnswered = { ids, taken in
            guard taken else { return NotificationCenter.default.post(name: StagedSignal.arrived, object: nil) }
            for id in ids { ShareIntake.release(id, root: SharedStaging.root()) }
        }
        grace.launched(now: Date())
        scheduleGraceRefresh()
        // Everything asked of the host comes after its start.
        front.onHost { host in await host.start() }
        // (Engine-sync slice) the app starts in front.
        front.onHost { host in await host.inFront() }
    }

    /// (Push slice, Codex round 1, R1) hands this link's sink to the push
    /// center: the one way a real push address reaches the host. Nothing
    /// when the laboratory's made-up token is in use, or (`PushCenter`) when
    /// the build has no push service.
    @MainActor
    func attachPushService() {
        followPushOwner(nil, in: nil)
    }

    /// The router supplies only ownership. Bind it here to this instance's
    /// own front, including when paired but offline. A lab link never joins.
    @MainActor
    func followPushOwner(_ owner: AssistantLinkRouter.Target?, in hosts: PushHosts?) {
        guard let sink = pushSink else { return }
        let center = PushCenter.shared
        if !center.isActive { PushCenter.shared.attach(hosts?.sink ?? sink) }
        guard let hosts, center.isActive else { return }
        var current: ChatScope?
        if let owner, !closing, !front.ended, isPaired, let scope = front.scope,
           snapshot.device == scope.device, snapshot.assistant == scope.assistant,
           scope.assistant == owner.assistant, scope.device == owner.pairing,
           front.chatIdentity == owner.chat, front.deletions(of: owner.assistant) == owner.generation {
            current = scope
        }
        if hosts.update(front, scope: current) { center.refreshHosts() }
    }

    #if DEBUG
    /// The test-only pairing shortcut (the `-pairCode` launch argument).
    /// It does not exist in a release build.
    func pairForTesting(code: String) {
        front.onHost { host in
            do {
                try await host.pair(payload: code)
            } catch {
                LiveLink.log.error("pairing was refused: \(String(describing: error), privacy: .public)")
            }
        }
    }
    #endif

    private func changed() {
        if wasOnline, !isOnline { offlineSince = Date() }
        wasOnline = isOnline
        grace.observe(online: isOnline, now: Date())
        scheduleGraceRefresh()
        // A name given in one chat is not another chat's (while the host
        // does not know which chat there is, it is the last one it knew).
        if let displayName, displayName.scope != front.place { self.displayName = nil }
        // An attempt that became a pairing is over as an attempt: closing
        // a screen later gives up nothing of it.
        if isPaired { attempts = [] }
        // The names shown, kept for what is said about an assistant while
        // the host cannot tell which assistants there are (its storage
        // cannot be read): "could not tell whether Bree was forgotten",
        // not a generic name.
        for assistant in assistants { shownNames[assistant.id] = assistant.name }
        unaskedPresses.removeAll { $0.3 != front.place }
        onChange?()
    }

    /// The last name shown for each assistant in this run (`notice`).
    private var shownNames: [String: String] = [:]

    private var snapshot: PhoneHost.Snapshot { front.snapshot }
    private var isOnline: Bool { snapshot.reconciled && snapshot.relaysUp > 0 && !snapshot.remote.unanswered }
    private var isPaired: Bool { !snapshot.indeterminate && snapshot.phase == .paired && snapshot.assistant != nil }

    // MARK: Pairing

    /// The code the scanner read or the user pasted: the same string
    /// either way (`briglia://pair?…`). BrigliaLink reads it strictly; a
    /// code that is not exactly one is refused, and nothing is written.
    func pair(code: String, completion: @escaping (PairingProblem?) -> Void) {
        // The answer comes back on the interface's thread, where the
        // closure was made and is used.
        let answer = OnInterfaceThread(completion)
        // The attempt belongs to the screen that asked: `cancelPairing`
        // revokes it. (An attempt before it that is still unanswered is
        // replaced by this one at the host, as a request is by another.)
        let ticket = PairingTicket()
        if let scannerConsent {
            guard scannerConsent.bind(code, ticket: ticket, cancel: { [weak self] in
                self?.attempts.removeAll { $0 === ticket }
                self?.front.cancel(ticket)
            }) else { completion(.withdrawn); return }
        }
        attempts.append(ticket)
        front.pair(code: code, ticket: ticket) { refusal in
            // `ChatFront` answers on the interface's thread.
            let problem: PairingProblem?
            switch refusal {
            case nil: problem = nil
            case .code?: problem = .notACode
            case .expired?: problem = .expired
            case .relay?: problem = .relay
            case .paired?: problem = .alreadyPaired
            case .withdrawn?: problem = .withdrawn
            case .unreadable?, .notReady?, .storage?, .key?, .tooLarge?, .offline?: problem = .storage
            }
            answer.value(problem)
        }
    }

    var pairing: PairingWait? {
        guard !snapshot.indeterminate, snapshot.phase == .pairing, let expires = snapshot.pairingExpires else { return nil }
        return PairingWait(name: snapshot.assistantName, expires: Date(timeIntervalSince1970: Double(expires)))
    }

    /// The computer removed this phone while the screen said
    /// "connecting…": said in its place, in plain words. Not "the computer
    /// did not answer": it answered, the answer was lost, and the phone
    /// was removed there since.
    var pairingRemoved: String? {
        guard front.removal != nil else { return nil }
        return L("This phone was removed on your computer while it was connecting. To connect it again, show a new code on your computer.")
    }

    func dismissPairingRemoved() {
        front.acknowledgeRemoval()
    }

    /// The pairing that is being made, or about to be, is given up: the
    /// attempt of the screen is revoked **now** (a code that still waits
    /// for the host is never handed over: no key, no request), and the
    /// request it already made is given up by its own device key
    /// (`ChatFront.cancel`). It has no chat, and giving it up never erases
    /// one (`PhoneHost.forget`). A request that was not made through an
    /// attempt of this object (the test-only shortcut) is given up as
    /// before, when the host reports it.
    func cancelPairing() {
        let tickets = attempts
        attempts = []
        for ticket in tickets { front.cancel(ticket) }
        guard tickets.isEmpty, !snapshot.indeterminate, snapshot.phase == .pairing, let assistant = snapshot.assistant else { return }
        front.forget(assistant: assistant)
    }

    /// The pairing with `assistantID` of this moment, as something a
    /// question on the screen can be bound to (nil: not paired with it).
    func pairingID(for assistantID: String) -> String? {
        front.pairing(with: assistantID)
    }

    func forget(assistantID: String, pairing: String?) {
        front.forget(assistant: assistantID, device: pairing) { result in
            // (When the chat cannot be written the pairing stands: the
            // chat's rows are settled before the link lets a pairing go.
            // The user is told: `ChatFront.complaint`, `notice` below.)
            if result != .ended { LiveLink.log.error("forget did not end the pairing") }
        }
    }

    @MainActor
    func remove(assistant: String, pairing: String, erase: Bool) async -> Bool {
        await front.remove(assistant: assistant, device: pairing, erase: erase)
    }

    /// Something the user asked for and that was not done, in plain
    /// words; what was not done and for which assistant is `ChatFront`'s.
    var notice: String? {
        func name(_ id: String) -> String { assistants.first { $0.id == id }?.name ?? shownNames[id] ?? "Briglia" }
        if let localNotice { return localNotice }
        switch front.complaint {
        case nil: return nil
        case .notForgotten(let assistant)?:
            return String(format: L("This phone is still connected to %@. It could not be forgotten just now. Try again in a moment."), name(assistant))
        case .forgetUnknown(let assistant)?:
            return String(format: L("This phone could not tell whether %@ was forgotten. If it is still here in a moment, forget it again."), name(assistant))
        case .notDeleted(let assistant)?:
            return String(format: L("The chat with %@ was not deleted. This phone could not save the request. Try again in a moment."), name(assistant))
        case .deleteUnknown(let assistant)?:
            return String(format: L("This phone could not tell whether the request to delete the chat with %@ was saved. If the chat is still here in a moment, delete it again."), name(assistant))
        }
    }

    func dismissNotice() {
        if localNotice != nil {
            localNotice = nil
            onChange?()
            return
        }
        front.acknowledge()
    }

    func deleteChat(assistantID: String) {
        // The name the user gave that assistant on this phone goes with
        // its chat.
        if displayName?.scope.assistant == assistantID { displayName = nil }
        front.delete(assistant: assistantID)
    }

    @MainActor
    func foreground() {
        behindNow = false
        // (Build 5) the extra time behind is no longer needed (its
        // connections are still up when the return comes within it).
        backgroundFlush?.returned()
        grace.foreground(now: Date())
        scheduleGraceRefresh()
        onChange?()
        front.onHost { host in await host.foreground() }
    }

    /// (Engine-sync slice) the app went behind: its computer is told.
    /// (Build 5) what the screens show is kept for the return (`ConnectionGrace`,
    /// the quiet return), and the app asks for extra time behind
    /// (`BackgroundFlush`): its connections stay up and what waits is sent,
    /// then they are closed cleanly before the time runs out.
    @MainActor
    func background() {
        leftState = assistants.first { $0.id == snapshot.assistant }?.state
        leftChat = front.place
        grace.background(online: isOnline, now: Date())
        scheduleGraceRefresh()
        front.onHost { host in await host.background() }
        let front = self.front
        // (Codex round 3) a second departure without a return between is the
        // same departure (the host counts it so too): its close stays valid.
        if !behindNow { departures += 1 }
        behindNow = true
        let departure = departures
        backgroundFlush?.entered(
            // (Codex rounds 1 and 2, finding 6) read without waiting for the
            // host: texts and files handed to its queue and not taken yet, then
            // what its last report says is still to go (publishes no relay took
            // yet, rows not handed to the link yet: uploads).
            pending: { [weak self] in
                front.sendsInFlight > 0 || front.snapshot.waitingPublishes > 0 || front.awaitingRelay
                    // (Codex round 3) a send the screens began and have not
                    // handed over yet (a voice note being encoded after Send).
                    || (self?.sendsPreparing?() ?? false)
            },
            // The close for this departure, begun at once off the main actor
            // (not behind the host's queue of work); if this departure has not
            // reached the host yet, once more in order behind it. The host
            // ignores a close for another departure, or after the return.
            close: {
                let host = front.host
                return Task.detached {
                    if await host.restConnections(departure: departure) { return true }
                    return await withCheckedContinuation { done in
                        front.onHost { host in done.resume(returning: await host.restConnections(departure: departure)) }
                    }
                }
            })
    }

    /// (Build 5) the paired assistant's state as the screens showed it when
    /// the app went behind (the quiet return shows it again).
    private var leftState: AssistantState?
    /// (Build 5, Codex round 1, finding 5) the chat `leftState` was of: it is
    /// shown again only for that chat (a wipe while behind is another chat).
    private var leftChat: ChatScope?
    /// (Build 5) the app's extra time behind; nil in the tests' links.
    @MainActor var backgroundFlush: BackgroundFlush?
    /// (Build 5) how many times the app went behind (the host counts the same).
    @MainActor private var departures = 0
    /// (Build 5) behind since the last departure (no return yet).
    @MainActor private var behindNow = false
    /// (Build 5, Codex round 3) whether the screens have begun a send they have
    /// not handed to the link yet (`AppStore.sendsPreparing`).
    @MainActor var sendsPreparing: (@MainActor () -> Bool)?

    /// (Media slice) the screens read the state again when the running grace
    /// ends (nothing else changes then); none when no grace runs. Called
    /// after every change of the grace, so no earlier one can stand.
    private func scheduleGraceRefresh() {
        graceLook.schedule(at: grace.refreshAt(online: isOnline, now: Date())) { [weak self] in
            guard let self else { return }
            self.onChange?()
            // A grace begun meanwhile has its own look (none stands then).
            self.scheduleGraceRefresh()
        }
    }

    // MARK: Reading

    /// The assistant the phone is paired with, first; then the assistants
    /// it keeps a chat of and is not connected to, the most recent first.
    var assistants: [Assistant] {
        var all: [Assistant] = []
        let live = isPaired ? snapshot.assistant : nil
        if let id = live {
            // (Round 1, R4) the computer's own name for its assistant, when
            // its document says one; the pairing's name otherwise.
            let told = front.remote?.state?.settings?.assistantName.flatMap { $0.isEmpty ? nil : $0 }
            let offered = PairingScanner.displayName(snapshot.assistantName)
            let name = told ?? displayName?.name ?? (offered.isEmpty ? "Briglia" : offered)
            let last = front.rows.last { $0.kind == .text }?.text ?? ""
            // Working or not, as the computer's last document said (its time
            // is the document's, not the task's start: `RemoteView.asOf`).
            // (Round 2, RR3) unknown when the computer has not said.
            let status = isOnline ? front.remote?.state?.status : nil
            var state = RemoteMapping.assistantState(online: isOnline, connecting: grace.connecting(online: isOnline, now: Date()),
                                                     offlineSince: offlineSince, status: status, stateAt: front.remote?.stateAt)
            // (Build 5) the quiet return: what was shown when the app left.
            if grace.holding(online: isOnline, now: Date()), let leftState, leftState != .disconnected, leftChat == front.place { state = leftState }
            all.append(Assistant(
                id: id, name: name, computer: "", version: status?.version ?? "", state: state, unread: 0,
                preview: last, accent: .chestnut))
        }
        for chat in front.known where chat.assistant != live {
            all.append(Assistant(
                id: chat.assistant, name: chat.name.isEmpty ? "Briglia" : chat.name, computer: "", version: "", state: .disconnected,
                unread: 0, preview: "", accent: .chestnut))
        }
        return all
    }

    /// The chat with an assistant as the phone has it: what it keeps of
    /// pairings that ended, then (when the phone is paired with it) the
    /// chat of this pairing and what the interface holds for it.
    func messages(for assistantID: String) -> [ChatMessage] {
        // Which rows are this assistant's chat is `ChatFront`'s to say.
        let shown = front.display(for: assistantID)
        let kept = shown.kept.compactMap { message(of: $0, archived: true) }
        return kept + shown.live.compactMap { message(of: $0, archived: false) } + shown.extras.map { item in
            switch item.kind {
            case .unsent: return ChatMessage(id: item.id, .user, at: item.at, item.text, delivery: .failed)
            case .notice: return ChatMessage(id: item.id, .assistant, at: item.at, item.text, origin: .notice)
            }
        }
    }

    private func message(of row: ChatRow, archived: Bool) -> ChatMessage? {
        let id = UUID(uuidString: row.localID) ?? UUID()
        let date = Date(timeIntervalSince1970: Double(row.sentAt) / 1000)
        switch row.direction {
        case .outgoing:
            let delivery: Delivery
            switch archived ? front.archivedMark(of: row) : front.mark(of: row) {
            case .sending: delivery = .sending
            case .waiting: delivery = .waiting
            case .sent: delivery = .sent
            case .received: delivery = .seen
            case .unsent: delivery = .failed
            case .refused: delivery = .refused
            case .unknown: delivery = .unknown
            case .resent: delivery = .resent
            }
            if row.kind == .file {
                // (Fifth slice) a file the user sent: shown from the phone's
                // own copy. A file is sent again by choosing it again (its
                // sealed bytes are not kept for a retry).
                let info = FileInfo.decoded(row.text) ?? FileInfo(name: "file", mime: "application/octet-stream")
                let state: FileShown.State = vault.url(scope: row.scope, id: row.localID).map { .kept($0) } ?? .notOnPhone
                let shown = FileShown(name: info.name, mime: info.mime, kind: info.kind, size: info.size, state: state)
                return ChatMessage(id: id, .user, at: date, "", attachments: [Attachment(id: id, kind: .file(shown))],
                                   delivery: FileShown.outgoing(delivery, code: row.code), canRetry: false)
            }
            // A text of a pairing that ended is sent again only by a tap,
            // and only while the phone is paired with that assistant.
            return ChatMessage(id: id, .user, at: date, row.text, delivery: FileShown.outgoing(delivery, code: row.code),
                               canRetry: !archived || front.canSendAgain)
        case .incoming:
            switch row.kind {
            case .text:
                if row.role == "user" { return ChatMessage(id: id, .user, at: date, row.text, delivery: .seen) }
                return ChatMessage(id: id, .assistant, at: date, row.text, origin: row.role == "notice" ? .notice : .reply)
            case .lost:
                return ChatMessage(id: id, .assistant, at: date, L("Some messages were not delivered."), origin: .notice)
            case .file:
                // (Fifth slice) a file of the assistant's stream: shown once it
                // is kept (fetched, checked, decrypted); while it is fetched,
                // and if it never came, the row says so.
                let info = FileInfo.decoded(row.text) ?? FileInfo(name: "file", mime: "application/octet-stream")
                // (Round 1, R10) "Receiving…" only in the live chat.
                // (Round 2, RR2) "not saved yet" while the host keeps trying.
                let state = FileShown.incoming(
                    code: row.code, kept: vault.url(scope: row.scope, id: row.localID), live: !archived,
                    unsaved: front.snapshot.filesUnsaved.contains(row.localID))
                let shown = FileShown(name: info.name, mime: info.mime, kind: info.kind, size: info.size, state: state)
                return ChatMessage(id: id, row.role == "user" ? .user : .assistant, at: date, "",
                                   attachments: [Attachment(id: id, kind: .file(shown))], delivery: .seen)
            case .control:
                return nil
            }
        }
    }

    /// The relays of the pairing with `assistantID`: none for an assistant
    /// the phone is not connected to (a connection the host keeps for a
    /// request that was left over is not a pairing's, and is not shown).
    func relays(for assistantID: String) -> [Relay] {
        guard isPaired, assistantID == snapshot.assistant else { return [] }
        return snapshot.relays.map { relay in
            let address = RelayAddress(relay.address)
            // (Engine-sync slice) the port too when it is not the scheme's
            // own: two relays of one host (a user's own, a laboratory's) are
            // told apart, and a set the computer changed is seen to change.
            let host = address.map { $0.port == ($0.secure ? 443 : 80) ? $0.host : $0.host + ":" + String($0.port) } ?? relay.address
            return Relay(id: relay.address, host: host, online: relay.up, latencyMs: 0)
        }
    }

    // MARK: Status and Settings (the computer's stage S8)

    /// What the computer reported in the chat of this pairing: only for the
    /// assistant the phone is paired with.
    private func report(for assistantID: String) -> RemoteDesk.Report? {
        guard isPaired, assistantID == snapshot.assistant else { return nil }
        return front.remote
    }

    @MainActor var enrollmentFront: ChatFront? { closing || front.ended ? nil : front }

    func assistantOperations(for assistantID: String) -> AssistantDesk.Report? {
        report(for: assistantID)?.operations
    }

    @MainActor
    func assistantIntent(_ intent: AssistantDesk.Intent, using access: AssistantDesk.Access) async -> Bool {
        guard !closing, assistantOperations(for: access.assistant)?.stands(on: access) == true else { return false }
        return await front.assistantIntent(intent, using: access)
    }

    func remote(for assistantID: String) -> RemoteView? {
        guard let report = report(for: assistantID) else { return nil }
        var view = RemoteMapping.view(report)
        // Presses the host did not ask at all are "not sent" too.
        for index in view.presses.indices where front.wasNotAsked(view.presses[index].id) { view.presses[index].outcome = .notSent }
        for (tag, ask, at, _) in unaskedPresses where front.wasNotAsked(tag) && !view.presses.contains(where: { $0.id == tag }) {
            view.presses.append(RemoteView.Press(id: tag, ask: ask, at: at, outcome: .notSent))
        }
        return view
    }

    func status(for assistantID: String) -> StatusSnapshot {
        let paired = isPaired && assistantID == snapshot.assistant
        return RemoteMapping.liveStatus(paired: paired, view: paired ? remote(for: assistantID) : nil,
                                        relaysOnline: snapshot.relaysUp, relaysTotal: snapshot.relays.count)
    }

    /// The computer's values (the live Settings pages show what is on its
    /// way beside them: `RemoteView.presses`).
    func settings(for assistantID: String) -> AssistantSettings {
        RemoteMapping.settings(report(for: assistantID)?.state)
    }

    func providers(for assistantID: String) -> [ProviderOption] {
        RemoteMapping.providers(report(for: assistantID)?.state)
    }

    /// The models the computer listed: those of the provider in use (the
    /// document carries one list).
    func models(for assistantID: String, providerID: String) -> [ModelOption] {
        guard let view = remote(for: assistantID), providerID == settings(for: assistantID).providerID else { return [] }
        return view.models
    }
    func models(for assistantID: String, kind: ProviderKind) -> [ModelOption] { [] }

    @discardableResult
    func run(_ command: PhoneCommand, assistantID: String) -> UUID? {
        if command.unifiedUpgrade, front.remote?.state?.status?.updates?.assistant != .default { return nil }
        return act(.command(command), assistantID: assistantID, chat: nil)
    }

    @discardableResult
    func changeRoute(_ change: RouteChange.Change, assistantID: String) -> UUID? {
        changeRoute(change, assistantID: assistantID, chat: nil)
    }

    /// (Fourth slice) the typed secret becomes a `PhoneSecret` here, at
    /// once, and travels on to the host in one closure; it is not kept.
    @discardableResult
    func provider(_ ask: ProviderAsk, secret: String?, assistantID: String, chat: String?) -> UUID? {
        guard isPaired, assistantID == snapshot.assistant else { return nil }
        var wrapped: PhoneSecret?
        if let secret {
            guard let made = PhoneSecret(secret) else { return nil }
            wrapped = made
        }
        // (Round 1, R1) refused before anything of it is kept (the front
        // refuses it too): a key typed into another field never reaches the
        // presses this link remembers, nor a title on the screen.
        guard ask.admits(wrapped) else {
            localNotice = L("Nothing was sent: check that the key is only in the key field and that every field is filled in.")
            onChange?()
            return nil
        }
        let kept = RemoteDesk.Ask.provider(ask)
        return note(front.ask(kept, secret: wrapped, expected: chat), kept)
    }

    func refreshRemote(assistantID: String) {
        guard isPaired, assistantID == snapshot.assistant else { return }
        front.refreshState()
    }

    func hostPicker(open: Bool, assistantID: String) {
        guard isPaired, assistantID == snapshot.assistant else { return }
        front.hostPicker(open: open)
    }

    func hostRetry(assistantID: String) {
        guard isPaired, assistantID == snapshot.assistant else { return }
        front.hostRetry()
    }

    /// Presses the front found nothing to ask in (no tag) are not kept;
    /// every other press is remembered with what it asked, so that one the
    /// host did not ask at all can still be shown as not sent.
    /// (Round 1, note) each with the chat it was pressed in, and dropped
    /// when that is no longer the chat the interface is in (`changed`).
    private var unaskedPresses: [(UUID, RemoteDesk.Ask, Date, ChatScope?)] = []

    private func note(_ tag: UUID?, _ ask: RemoteDesk.Ask) -> UUID? {
        guard let tag else { return nil }
        unaskedPresses.append((tag, ask, Date(), front.place))
        if unaskedPresses.count > 16 { unaskedPresses.removeFirst(unaskedPresses.count - 16) }
        return tag
    }


    // MARK: Writing

    /// What is in the composer is `ChatFront`'s: it belongs to the chat it
    /// was begun in, and goes with it.
    func composer(for assistantID: String) -> ComposerState {
        guard isPaired, assistantID == snapshot.assistant else { return ComposerState() }
        let files = front.draftFiles.map { file in
            // (Media slice) a video travels as a plain file: the tray tells it by its type.
            let kind: PickedFile.Kind = file.mime.hasPrefix("video/") ? .video : PickedFile.Kind(rawValue: file.fileClass.rawValue) ?? .file
            var shown = ComposerFile(id: file.id, name: file.name, kind: kind, size: file.bytes.count)
            shown.poster = file.poster
            switch file.original {
            case .copy(let bytes, _, _, _)? where bytes.count > BlossomClient.maximumFileBytes:
                // (Codex round 1, R1) as the transport sees it: too large.
                shown.fullTooLarge = true
            case .copy(let bytes, let name, _, _)?:
                shown.fullSize = bytes.count
                shown.fullName = name
            case .tooLarge?:
                shown.fullTooLarge = true
            case nil:
                break
            }
            return shown
        }
        return ComposerState(text: front.draft, recording: front.isRecording, files: files, fullQuality: front.draftFullQuality)
    }

    func compose(_ text: String, for assistantID: String) {
        guard isPaired, assistantID == snapshot.assistant else { return }
        front.compose(text)
    }

    func record(_ on: Bool, for assistantID: String) {
        guard isPaired, assistantID == snapshot.assistant else { return }
        front.record(on)
    }

    /// Text typed in the app is always ordinary text, never a command
    /// (owner decision): it goes to the link as it is, whatever it says,
    /// into the chat it was typed in.
    func sendComposed(to assistantID: String, compressTooLarge: Bool) {
        guard isPaired, assistantID == snapshot.assistant else { return }
        front.sendDraft(compressTooLarge: compressTooLarge)
    }

    func setFullQuality(_ on: Bool, for assistantID: String) {
        guard isPaired, assistantID == snapshot.assistant else { return }
        front.setFullQuality(on)
    }

    /// (Fifth slice) the voice note goes as a file of class `voice`: the
    /// computer transcribes it with its own transcription.
    func sendRecording(_ audio: PickedFile?, to assistantID: String, compressTooLarge: Bool, voiceOnly: Bool) {
        guard isPaired, assistantID == snapshot.assistant else { return }
        front.finishRecording(audio.map(LiveLink.outgoing), compressTooLarge: compressTooLarge, voiceOnly: voiceOnly)
        if audio == nil { front.note(L("The voice note could not be recorded.")) }
    }

    func attach(_ file: PickedFile, for assistantID: String) {
        guard isPaired, assistantID == snapshot.assistant else { return }
        front.attach(LiveLink.outgoing(file))
    }

    func detach(_ fileID: UUID, for assistantID: String) {
        guard isPaired, assistantID == snapshot.assistant else { return }
        front.detach(fileID)
    }

    func filesLeaving(for assistantID: String) -> Set<UUID> {
        isPaired && assistantID == snapshot.assistant ? front.filesLeaving : []
    }

    static func outgoing(_ file: PickedFile) -> OutgoingFile {
        let fileClass: LinkEnvelope.FileClass = switch file.kind {
        case .photo: .photo
        case .voice: .voice
        // (Media slice) the link has no class for a video: a plain file.
        case .file, .video: .file
        }
        var outgoing = OutgoingFile(id: file.id, bytes: [UInt8](file.data), name: file.name, mime: file.mime, fileClass: fileClass, dimensions: file.dimensions)
        switch file.fullQuality {
        case .original(let data, let name, let mime, let dimensions)?:
            outgoing.original = .copy(bytes: [UInt8](data), name: name, mime: mime, dimensions: dimensions)
        case .tooLarge(let size)?:
            outgoing.original = .tooLarge(size)
        case nil:
            break
        }
        // (Build 3) the tray's thumbnail stays on the phone (`resolved` drops it).
        outgoing.poster = file.poster
        return outgoing
    }

    /// A draft handed over whole (nothing in the interface does that on
    /// the real layer today; the composer goes through `sendComposed`).
    func send(_ draft: Draft, to assistantID: String) {
        let text = draft.text
        guard isPaired, assistantID == snapshot.assistant else { return }
        if draft.voice != nil || !draft.attachments.isEmpty {
            // The composer hands real files over (`attach`); a draft's
            // sample attachments are the sample data's.
            front.note(L("Choose files with the + button to send them."))
        }
        guard !text.isEmpty else { return }
        front.send(text)
    }

    func retry(_ messageID: UUID, assistantID: String) {
        guard isPaired, assistantID == snapshot.assistant else { return }
        front.retry(messageID)
    }

    /// (Round 2, RR1 and RR4; the owner's decision of 2026-11-26) the
    /// assistant's name is the computer's and read-only on the phone: nothing
    /// is asked (the CLI's rename is a shared proposal with a bare `confirm`;
    /// `PhoneCommand.allowed` refuses its lines anyway). The screens offer no
    /// rename with the real link layer (`AppStore.namesAreEditable`).
    func rename(assistantID: String, to name: String) {}

    /// (Round 1, R4) what the app says about something it could not send
    /// at all, until it is seen.
    private var localNotice: String?

    // MARK: Questions bound to their chat (round 1, R2)

    func chatID(for assistantID: String) -> String? {
        guard isPaired, assistantID == snapshot.assistant else { return nil }
        return front.chatIdentity
    }

    func composerGeneration(for assistantID: String) -> Int { front.deletions(of: assistantID) }

    /// (Build 5) the host has reported, and its storage can be read.
    var stateKnown: Bool { front.hasReported && !snapshot.indeterminate }

    @discardableResult
    func act(_ ask: RemoteDesk.Ask, assistantID: String, chat: String?) -> UUID? {
        guard isPaired, assistantID == snapshot.assistant else { return nil }
        if case .command(let command) = ask, command.unifiedUpgrade {
            // The question may outlive its snapshot (including a later
            // size omission). Never substitute a newer token pair or id.
            guard command.line != nil, front.remote?.hasSeenUpdates == true else { return nil }
        }
        return note(front.ask(ask, expected: chat), ask)
    }

    @discardableResult
    func changeRoute(_ change: RouteChange.Change, assistantID: String, chat: String?) -> UUID? {
        guard let report = report(for: assistantID), let state = report.state else { return nil }
        let route = state.settings?.route ?? state.status?.route ?? RemoteState.Route()
        // (Host picker, plan §10.1) a host change's `expect` is not taken
        // from this document: the host replaces it with the authoritative
        // reading's view when it sends (`RemoteDesk.hostRoute`), or sends
        // nothing.
        let ask = RemoteDesk.Ask.route(RouteChange(change: change, expect: route))
        return note(front.ask(ask, expected: chat), ask)
    }

    /// The user chose an assistant to look at: when it is not the one the
    /// phone is paired with, the host reads what the phone keeps of it.
    func markRead(assistantID: String) {
        front.view(assistant: isPaired && assistantID == snapshot.assistant ? nil : assistantID)
    }

    // The computer sends no buttons at this stage (`menu` has no producer).
    func choose(_ choice: Choice, in messageID: UUID, assistantID: String) {}

    /// Status › Stop, after its confirmation.
    func stop(assistantID: String) {
        guard isPaired, assistantID == snapshot.assistant else { return }
        _ = note(front.ask(.stop), .stop)
    }

    func perform(_ action: AssistantAction, assistantID: String) {
        switch action {
        case .freeMemory: run(.prune, assistantID: assistantID)
        case .restart: run(.restart, assistantID: assistantID)
        case .update: run(.upgrade, assistantID: assistantID)
        case .saveBackup: run(.exportMind(lite: false), assistantID: assistantID)
        case .refreshIdentity: run(.rotateAffinity, assistantID: assistantID)
        case .raiseLimit(let dollars): run(.moreToday(Int(dollars)), assistantID: assistantID)
        }
    }

    /// Settings bound to the screen's switches: every value that differs
    /// from what is shown becomes the one command (or route change) that
    /// means it; a value the phone cannot change is left alone.
    func update(_ settings: AssistantSettings, assistantID: String) {
        guard isPaired, assistantID == snapshot.assistant else { return }
        let shown = self.settings(for: assistantID)
        for command in RemoteMapping.commands(from: shown, to: settings) { run(command, assistantID: assistantID) }
        for change in RemoteMapping.routeChanges(from: shown, to: settings) { changeRoute(change, assistantID: assistantID) }
        onChange?()
    }

    func addProvider(_ request: ProviderRequest, assistantID: String, completion: @escaping (ProviderCheck) -> Void) {
        completion(.failed(L("This version of the app cannot change settings on the computer yet.")))
    }
    func removeProvider(_ providerID: String, assistantID: String) {}
    func chatGPTSignInURL(assistantID: String) -> URL { URL(string: "about:blank")! }
    func finishChatGPTSignIn(assistantID: String, completion: @escaping (ProviderCheck) -> Void) {
        completion(.failed(L("This version of the app cannot change settings on the computer yet.")))
    }
}

#if DEBUG
/// Test only: the chat store of a debug build that was launched with
/// `-labFault chat` or `-labFault chat-unknown` (the interface tests of
/// `tools/removal-scene.sh`), so that a test can see, on the screen, what
/// the app says when "forget" or "delete this chat" could not be done, or
/// when it is not known whether it was. It passes everything else on. It
/// does not exist in a release build (`tools/release-check.sh` looks).
///
/// - `refuses`: it cannot write down the end of a pairing, nor a request
///   to delete a chat (nothing is written).
/// - `writesAndFails`: a request to delete a chat **is** written, the
///   write reports a failure, and the list of requests cannot be read for
///   a while afterwards: not known.
private final class LabFaultChatStore: ChatStore, @unchecked Sendable {
    struct Refused: Error {}
    enum Mode { case refuses, writesAndFails }

    private let inner: any ChatStore
    private let mode: Mode
    private let lock = NSLock()
    private var blindUntil: Date?

    init(inner: any ChatStore, mode: Mode) {
        self.inner = inner
        self.mode = mode
    }

    func rows(of assistant: String) -> Stored<[ChatRow]> { inner.rows(of: assistant) }
    var updateRequests: any UpdateRequestStore { inner.updateRequests }
    var assistantOperations: (any AssistantOperationStore)? { inner.assistantOperations }
    func add(_ row: ChatRow) throws { try inner.add(row) }
    func setState(_ state: ChatRow.State, code: String?, itemID: String, scope: ChatScope) throws {
        try inner.setState(state, code: code, itemID: itemID, scope: scope)
    }
    func resubmit(localID: String, itemID: String, scope: ChatScope) throws { try inner.resubmit(localID: localID, itemID: itemID, scope: scope) }
    func setIncomingCode(_ code: String?, localID: String, scope: ChatScope) throws { try inner.setIncomingCode(code, localID: localID, scope: scope) }
    func erase(assistant: String) throws { try inner.erase(assistant: assistant) }
    func eraseChat(continuing scope: ChatScope, file: LinkFileProbe.Contents) throws {
        try inner.eraseChat(continuing: scope, file: file)
    }
    func erase(assistant: String, before wipe: Int64) throws { try inner.erase(assistant: assistant, before: wipe) }
    func owePurge(assistant: String, before wipe: Int64) throws { try inner.owePurge(assistant: assistant, before: wipe) }
    func purges() -> Stored<[Purge]> { inner.purges() }
    func releasePurge(assistant: String, before wipe: Int64) throws { try inner.releasePurge(assistant: assistant, before: wipe) }
    func known() -> Stored<[KnownChat]> { inner.known() }
    func endPairing(_ scope: ChatScope, name: String, held: Set<String>, at: Int64) throws {
        if mode == .refuses { throw Refused() }
        try inner.endPairing(scope, name: name, held: held, at: at)
    }
    func carry(localID: String, as row: ChatRow) throws { try inner.carry(localID: localID, as: row) }
    func owe(assistant: String) throws {
        if mode == .refuses { throw Refused() }
        try inner.owe(assistant: assistant)
        lock.lock()
        blindUntil = Date().addingTimeInterval(LabFaultChatStore.blindSeconds)
        lock.unlock()
        throw Refused()
    }
    func owed() -> Stored<[String]> {
        lock.lock()
        let blind = blindUntil.map { Date() < $0 } ?? false
        lock.unlock()
        return blind ? .unreadable : inner.owed()
    }
    func release(assistant: String) throws { try inner.release(assistant: assistant) }

    /// How long the list of requests cannot be read after the write that
    /// reported a failure: long enough to be seen on the screen.
    static let blindSeconds: TimeInterval = 25
}

/// Test only: the link's file of a debug build that was launched with
/// `-labFault link-unknown`. The save that ends a pairing is written, reports
/// a failure, and the file cannot be read for a while afterwards: whether
/// the pairing ended is not known then. So an interface test can see what
/// the app says about a "forget" of which it does not know what became.
/// It does not exist in a release build.
private final class LabFaultLinkStorage: PhoneLinkFiles, @unchecked Sendable {
    struct Refused: Error {}

    private var inner: any PhoneLinkFiles
    private let lock = NSLock()
    private var blindUntil: Date?

    init(inner: any PhoneLinkFiles) {
        self.inner = inner
    }

    func removeAbandonedWrites() throws { try inner.removeAbandonedWrites() }

    func load(_ file: LinkFile) -> LinkStored {
        lock.lock()
        let blind = blindUntil.map { Date() < $0 } ?? false
        lock.unlock()
        return blind ? .unreadable : inner.load(file)
    }

    func save(_ file: LinkFile, _ bytes: [UInt8]) throws {
        let before = LinkFileProbe.read(inner.load(file))
        try inner.save(file, bytes)
        // The save that ends a pairing, and no other.
        guard file == .app, before?.paired == true, LinkFileProbe.read(bytes)?.paired == false else { return }
        lock.lock()
        blindUntil = Date().addingTimeInterval(LabFaultLinkStorage.blindSeconds)
        lock.unlock()
        throw Refused()
    }

    /// Long enough to be seen on the screen, and short enough for the
    /// host's third look at the file (1 s, 5 s, then 15 s after a failed
    /// reading) to find it readable again.
    static let blindSeconds: TimeInterval = 14
}
#endif
