import BrigliaLink
import Foundation

/// Why something that a computer's first assistant carries out can't be done
/// just now. The entry stays, grey, with this sentence: it never goes away
/// without a word.
enum AssistantObstacle: Equatable {
    case full, updateApp, update, busy, unavailable, loading, waiting, unconfirmed
    /// Only another assistant of that computer is connected.
    case first
    /// The computer said that this iPhone may not change it any more, and
    /// can't be reached since. The old connection has to go before a new
    /// scan of that computer is taken: `alone` tells which button does that,
    /// in the settings of the assistant with this name.
    case ended(name: String, alone: Bool)
    case recording
    /// The first assistant, by name. `offline`: it is the one to change.
    case off(String), unreachable(String), offline(String), working(String)

    /// "New assistant" of a computer in the list, without a `DrawerCreation`.
    @MainActor
    init?(creatingOn section: AssistantPanel.Section, in store: AppStore) {
        guard let router = store.scannerRouter, section.id != .disconnected, let main = section.rows.first else { return nil }
        let report = main.target.flatMap { router.assistantOperations(for: $0.assistant)?.displayed }
        if section.rows.count > 7 {
            self = .full
        } else if let contact = Self.contact(section, in: store) {
            // An old Mac app doesn't get newer while the list is on its way.
            self = [.loading, .waiting].contains(contact) && report?.known?.reason == .updateHost ? .updateApp : contact
        } else {
            switch report?.directory?.reason {
            case .full: self = .full
            case .updateHost: self = .updateApp
            case .busy: self = .busy
            case .unavailable: self = .unavailable
            case nil:
                if store.isRecording || store.voiceOrigin != nil { self = .recording }
                else if report?.pending != nil { self = .unconfirmed }
                else { self = report?.refreshing == true ? .loading : .busy }
            }
        }
    }

    /// Name, character and deletion of an assistant in a computer's list.
    /// `member` nil: the one whose chat is open. Nil also for a computer that
    /// never sent a list: there only it can change them.
    @MainActor
    init?(editing member: AssistantSettingsScope.Member? = nil, in store: AppStore) {
        let panel = store.assistantPanel
        guard store.scannerRouter != nil, let member = member ?? panel.current?.member,
              let section = panel.sections.first(where: { $0.id == .computer(member.computer) }),
              let main = section.rows.first else { return nil }
        if let contact = Self.contact(section, in: store) {
            if case .unreachable = contact, main.member == member { self = .offline(main.name) } else { self = contact }
            return
        }
        let report = main.target.flatMap { store.aiReport(for: $0) }
        if store.isRecording || store.voiceOrigin != nil { self = .recording }
        else if report?.deferred != nil || report?.picker?.change?.status == .pending { self = .working(main.name) }
        else if report?.pending != nil { self = .unconfirmed }
        else if report?.directory?.reason == .busy { self = .busy }
        else if report?.directory?.reason == .unavailable { self = .unavailable }
        else { self = report?.refreshing == true ? .loading : .waiting }
    }

    /// Nil once the computer's current list is there.
    @MainActor
    private static func contact(_ section: AssistantPanel.Section, in store: AppStore) -> Self? {
        guard let main = section.rows.first, let target = main.target,
              let report = store.scannerRouter?.assistantOperations(for: target.assistant)?.displayed else { return .waiting }
        if let computer = report.computer, computer.hex != target.assistant { return .first }
        switch main.state {
        case .off, .failed: return .off(main.name)
        case .unreachable, .disconnected:
            guard report.revoked else { return .unreachable(main.name) }
            return .ended(name: (section.rows.first(where: \.selected) ?? main).name, alone: section.rows.count == 1)
        case .connecting: return .waiting
        case .ready, .working, .unknown: break
        }
        if report.access != nil, report.directory != nil { return nil }
        let version = store.assistants.first { $0.chatTarget == target }?.version ?? ""
        let old = RemoteState.Status.hasNoList(version)
        // Also after going back to such a version: its last list is still known.
        if old { return .update }
        return report.refreshing ? .loading : .waiting
    }

    /// The sentence of `ended`. Nil: any other reason.
    var endedText: String? {
        if case .ended = self { return text }
        return nil
    }

    var text: String {
        switch self {
        case .full: L("creation.full")
        // It is also the reason while an earlier version still runs in the
        // background after an update, until the computer is restarted.
        case .updateApp: L("Update Briglia for Mac on this computer first. If it's already up to date, restart the computer.")
        case .update: L("Update Briglia on this computer first.")
        case .busy: L("creation.busy")
        case .unavailable: L("The computer can't change its assistants just now. Check Briglia there.")
        case .loading: L("Loading…")
        case .waiting: L("The computer hasn't answered yet.")
        case .unconfirmed: L("The computer hasn't confirmed an earlier change yet. Check that Briglia is on there.")
        case .first: L("creation.unavailable")
        // The buttons' own words.
        case .ended(let name, true):
            String(format: L("ended.forget"), String(format: L("Forget %@ on this phone"), name), L("Assistants"))
        case .ended(let name, false): String(format: L("ended.remove"), L("disconnect.remove"), name)
        case .recording: L("Finish the recording first.")
        case .off(let name): String(format: L("This needs %@, which is off."), name)
        case .unreachable(let name): String(format: L("This needs %@, which can't be reached just now."), name)
        case .offline(let name): String(format: L("%@ is offline"), name)
        case .working(let name): String(format: L("Waiting for %@ to finish"), name)
        }
    }
}
