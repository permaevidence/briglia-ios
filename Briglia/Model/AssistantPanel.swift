import Foundation

/// A snapshot for both the chat heading and the drawer. Reading this value
/// never navigates, acknowledges messages or starts discovery.
struct AssistantPanel {
    /// Supply only authenticated directories, bound to the exact main link
    /// that provided them. Its assistant public key identifies the computer.
    /// A cached directory can still describe membership while main is down.
    struct Computer {
        let main: AssistantTarget
        let name: String
        let revision: String
        let reachable: Bool
        let canCreate: Bool
        let members: [Member] // main first, including entries awaiting pairing
    }

    struct Member {
        enum State: Equatable { case ready, working, off, failed, unknown }
        let profile: String
        let generation: String
        let name: String
        let character: String
        let state: State
        /// Discovery supplies the published target only after authenticating
        /// the key for this profile and generation. Never look it up by name.
        let target: AssistantTarget?
    }

    struct Creation: Equatable {
        let main: AssistantTarget
        let revision: String
    }

    enum Portrait: String {
        case bree, ginger, tofu, domino, rigatoni, hugo, mango, verdi
    }

    enum State: Equatable {
        case ready, working, off, failed, unknown, connecting, unreachable, disconnected

        /// Only this assistant is not running. The computer answers.
        var notRunning: Bool { self == .off || self == .failed }
        /// Nobody can answer just now, as the header says.
        var silent: Bool { notRunning || self == .connecting || self == .unreachable }

        init(_ state: AssistantState) {
            switch state {
            case .idle: self = .ready
            case .working: self = .working
            case .unknown: self = .unknown
            case .offline: self = .unreachable
            case .connecting: self = .connecting
            case .disconnected: self = .disconnected
            }
        }

        init(_ state: Member.State) {
            switch state {
            case .ready: self = .ready
            case .working: self = .working
            case .off: self = .off
            case .failed: self = .failed
            case .unknown: self = .unknown
            }
        }
    }

    struct Row: Identifiable {
        enum ID: Hashable {
            case link(String)
            case member(computer: String, profile: String, generation: String, place: String?)
        }

        let id: ID
        let name: String
        let portrait: Portrait?
        let accent: AssistantAccent
        let state: State
        let unread: Int
        let target: AssistantTarget?
        let selected: Bool
    }

    struct Section: Identifiable {
        enum ID: Hashable {
            case computer(String)
            case individual(String)
            case disconnected
        }

        let id: ID
        var name: String
        let unreachable: Bool
        let rows: [Row]
        let creation: Creation?

        /// The one that is working. Nil: several are, none is, or of one of
        /// them it isn't known.
        var onlyWorking: Row? {
            let idle: [State] = [.ready, .off, .failed]
            let others = rows.filter { !idle.contains($0.state) }
            return others.count == 1 && others[0].state == .working ? others[0] : nil
        }
    }

    let sections: [Section]
    let current: Row?
    let subtitle: String?
    let otherUnread: Int

    init(assistants: [Assistant], selected: AssistantTarget?, computers: [Computer] = []) {
        let byKey = Dictionary(grouping: assistants, by: \.id)
        let links = assistants.filter {
            byKey[$0.id]?.count == 1 && $0.chatTarget?.assistant == $0.id && $0.chatTarget?.place != nil
        }
        let published = Dictionary(uniqueKeysWithValues: links.map { ($0.id, $0) })
        let claims = Dictionary(grouping: computers.flatMap { $0.members.compactMap(\.target) }, by: \.assistant)
        var grouped = Set<String>()
        var result: [Section] = []
        for computer in computers {
            let main = computer.main
            let members = computer.members
            let targets = members.compactMap(\.target)
            // A conflicting, stale or partial binding cannot transfer a
            // portrait, state or management action to a replacement chat.
            guard (1...8).contains(members.count), members.first?.target == main,
                  !main.assistant.isEmpty, !computer.revision.isEmpty,
                  Set(members.map(\.profile)).count == members.count,
                  members.allSatisfy({ !$0.profile.isEmpty && !$0.generation.isEmpty }),
                  targets.allSatisfy({ target in
                      claims[target.assistant]?.count == 1 &&
                      target.pairing?.isEmpty == false && target.chat?.isEmpty == false &&
                      published[target.assistant]?.chatTarget == target &&
                      published[target.assistant]?.state.isDisconnected == false
                  }), let primary = published[main.assistant] else { continue }

            let reachable = computer.reachable && !primary.state.isOffline && primary.state != .connecting
            let rows = members.map { member in
                let link = member.target.flatMap { published[$0.assistant] }
                let state: State
                if reachable, let link, member.state == .working || (member.state == .ready && link.state.isWorking) {
                    // Free or working is what its own chat says. The list
                    // may be from before the task began or ended.
                    state = State(link.state)
                } else if reachable, member.state != .unknown || link == nil {
                    state = State(member.state)
                } else if let link, reachable || link.id != main.assistant {
                    // Independent links keep reporting even without main.
                    state = State(link.state)
                } else {
                    state = primary.state == .connecting ? .connecting : .unreachable
                }
                return Row(id: .member(computer: main.assistant, profile: member.profile,
                                       generation: member.generation, place: member.target?.place),
                           name: member.name, portrait: Portrait(rawValue: member.character),
                           accent: link?.accent ?? .chestnut, state: state, unread: max(0, link?.unread ?? 0),
                           target: member.target, selected: selected != nil && selected == member.target)
            }
            grouped.formUnion(targets.map(\.assistant))
            let canCreate = reachable && computer.canCreate && members.count < 8 && members.first?.state != .off
            result.append(Section(id: .computer(main.assistant), name: computer.name, unreachable: !reachable,
                                  rows: rows, creation: canCreate ? Creation(main: main, revision: computer.revision) : nil))
        }

        // Old peers, extra-only pairings and links awaiting resolution each
        // stand alone. A label is useful for display but proves no membership.
        var kept: [Row] = []
        for link in links where !grouped.contains(link.id) {
            guard let target = link.chatTarget, let place = target.place else { continue }
            let row = Row(id: .link(place), name: link.name, portrait: link.portrait, accent: link.accent,
                          state: State(link.state), unread: max(0, link.unread), target: target,
                          selected: selected == target)
            if link.state.isDisconnected {
                kept.append(row)
            } else {
                result.append(Section(id: .individual(place), name: link.computer, unreachable: false,
                                      rows: [row], creation: nil))
            }
        }

        // Disambiguate repeated display labels in the heading as well as
        // the list. Order by key so a refresh that reorders the same rows
        // preserves these hints. The ordinal is never a routing key.
        let labels = Dictionary(grouping: result.indices, by: { result[$0].name })
        for (name, indices) in labels where !name.isEmpty && indices.count > 1 {
            let ordered = indices.sorted {
                (result[$0].rows.first?.target?.assistant ?? "") < (result[$1].rows.first?.target?.assistant ?? "")
            }
            for (offset, index) in ordered.enumerated() {
                result[index].name = "\(name) · \(offset + 1)"
            }
        }
        let multiple = result.count > 1
        if !kept.isEmpty {
            result.append(Section(id: .disconnected, name: "", unreachable: false, rows: kept, creation: nil))
        }
        sections = result
        let selectedSection = result.first { $0.rows.contains(where: \.selected) }
        current = selectedSection?.rows.first(where: \.selected)
        subtitle = multiple && selectedSection?.name.isEmpty == false ? selectedSection?.name : nil
        otherUnread = result.flatMap(\.rows).reduce(0) { count, row in
            guard !row.selected else { return count }
            return count + min(row.unread, Int.max - count)
        }
    }

    /// Check the original tap against a fresh snapshot. AppStore.selectChat
    /// checks the underlying route once more before changing selection.
    func selection(for row: Row) -> AssistantTarget? {
        guard let target = row.target,
              sections.contains(where: { $0.rows.contains { $0.id == row.id && $0.target == target } })
        else { return nil }
        return target
    }

    /// The open assistant stands in its computer's list, so what is said is
    /// about it and not about the computer.
    var listsCurrent: Bool {
        if case .member? = current?.id { return true }
        return false
    }

    /// Whether the phone can let go of the open assistant by itself. One of
    /// several on a computer goes with its computer.
    var canForgetCurrent: Bool {
        !sections.contains { section in
            guard case .computer = section.id else { return false }
            return section.rows.count > 1 && section.rows.contains(where: \.selected)
        }
    }

    func permits(_ creation: Creation) -> Bool {
        sections.contains { $0.creation == creation }
    }

    static func canScan(isLive: Bool, stateKnown: Bool, hasConnection: Bool) -> Bool {
        stateKnown && (!isLive || !hasConnection)
    }

    static func badge(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return count > 99 ? "99+" : String(count)
    }
}

extension AssistantPanel.State {
    /// What to say of an assistant that is not running although its computer
    /// answers. Nil: any other state.
    func halted(_ name: String) -> (title: String, detail: String)? {
        switch self {
        case .off: return (String(format: L("%@ is off"), name), L("Messages wait until it's on again."))
        case .failed: return (String(format: L("%@ didn't start"), name), L("Open Briglia on the computer and turn it on again."))
        default: return nil
        }
    }

    /// Why nothing can be read of the assistant just now. Nil: its answer is
    /// on the way. `late`: it was asked a while ago.
    func unread(_ name: String, late: Bool) -> String? {
        if let halted = halted(name) { return halted.title + ". " + L("This page updates once it's running.") }
        if self == .unreachable { return L("Your computer can't be reached. This page updates when it's back.") }
        return late ? L("Your computer hasn't answered yet. It may be off or asleep. This page updates when it answers.") : nil
    }
}
