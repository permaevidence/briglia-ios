import BrigliaLink
import Foundation

/// Capture both ends of a gesture. A pairing epoch can change without
/// changing the chat's display name, device key or wipe generation.
struct ChatOrigin: Equatable {
    let chat: AssistantTarget?
    let selection: AppStore.SelectionIntent
    let lastChatSelection: AppStore.SelectionIntent?
    let owner: AssistantJournal.Owner?

    init(_ store: AppStore) {
        chat = store.target
        selection = store.selection
        lastChatSelection = store.lastChatSelection
        owner = chat.flatMap { store.aiReport(for: $0)?.access?.owner }
    }

    /// The owner is unknown while the connection rests or comes back. That
    /// is not another owner: what is open stays open.
    func current(in store: AppStore) -> Bool {
        let now = ChatOrigin(store)
        return chat != nil && chat == now.chat && selection == now.selection &&
            lastChatSelection == now.lastChatSelection && store.current?.chatTarget == chat &&
            (owner == nil || now.owner == nil || owner == now.owner)
    }
}

/// A drawer button describes exactly one operation or one editable form.
/// A retry survives roster changes, but a button drawn before those changes
/// cannot be used to acquire a new reading.
struct DrawerCreation: Equatable {
    let origin: ChatOrigin
    let source: AssistantPanel.Creation
    let access: AssistantDesk.Access
    let primary: AssistantIdentity
    let pending: AssistantOperation?
    let reservation: UUID?

    var recovering: Bool { pending != nil || reservation != nil }

    // Include wire bytes in synthesized equality (canonical Unicode
    // equivalence is insufficient for a journal retry).
    private let bytes: Data?

    @MainActor
    init?(_ section: AssistantPanel.Section, store: AppStore, previous: NewAssistantModel?) {
        let origin = ChatOrigin(store)
        guard case .computer(let key) = section.id, let main = section.rows.first?.target,
              key == main.assistant, !section.unreachable, store.scannerRouter != nil,
              origin.current(in: store), !store.isRecording, store.voiceOrigin == nil,
              let report = store.aiReport(for: main), let access = report.access,
              let directory = report.directory, directory.computer.hex == key,
              let primary = directory.entries.first?.identity, primary.key?.hex == key,
              section.rows.first?.id == .member(computer: key, profile: primary.id,
                                                generation: primary.generation, place: main.place),
              primary.isMain, directory.entries.first?.state != .off else { return nil }
        if let basis = report.picker?.context {
            guard basis.computer == directory.computer, basis.target == primary else { return nil }
        }
        let source = AssistantPanel.Creation(main: main, revision: String(directory.revision))
        if let pending = report.pending {
            guard case .create = pending.action, pending.computer == directory.computer,
                  pending.target == primary, let revision = pending.revision, revision <= directory.revision,
                  report.receipt == nil else { return nil }
        } else if previous == nil {
            guard section.creation == source, directory.canCreate else { return nil }
        }
        self.origin = origin
        self.source = source
        self.access = access
        self.primary = primary
        self.pending = report.pending
        bytes = report.pending.map { Data($0.json.encoded().utf8) }
        self.reservation = previous?.id
    }

    func ownsMain(in store: AppStore) -> Bool {
        guard store.captureChat(source.main.assistant) == source.main else { return false }
        // No answer just now: nothing says that it is another one.
        guard let report = store.aiReport(for: source.main) else { return true }
        guard report.access?.owner == access.owner else { return false }
        if let directory = report.directory {
            guard directory.computer.hex == source.main.assistant, directory.entries.first?.identity == primary else {
                return false
            }
        }
        if let basis = report.picker?.context {
            guard basis.computer.hex == source.main.assistant, basis.target == primary else { return false }
        }
        return true
    }
}
