import Foundation

/// Whom a change of one of the computer's settings reaches (accounts, keys,
/// web search, voice notes). They belong to the first assistant and serve the
/// others too; changed from another assistant, they change for that one only,
/// and it keeps its own from then on. The phone isn't told which ones have
/// their own, so the words leave that open.
enum SettingsReach: Equatable {
    case all(count: Int, computer: String)
    case only(name: String, first: String, count: Int, computer: String)

    /// Nil: the computer has one assistant, or its list is not known.
    init?(_ panel: AssistantPanel) {
        guard let section = panel.sections.first(where: { $0.rows.contains(where: \.selected) }),
              case .computer = section.id else { return nil }
        self.init(names: section.rows.map(\.name), selected: section.rows.firstIndex(where: \.selected), computer: section.name)
    }

    /// `names`: the first assistant first.
    init?(names: [String], selected: Int?, computer: String) {
        guard names.count > 1, let selected, names.indices.contains(selected) else { return nil }
        self = selected == 0 ? .all(count: names.count, computer: computer)
            : .only(name: names[selected], first: names[0], count: names.count, computer: computer)
    }

    @MainActor
    init?(_ store: AppStore) {
        if store.isLive {
            self.init(store.assistantPanel)
        } else {
            // The sample data has no lists: one computer is one name.
            let rows = store.assistants.filter { $0.computer == store.current?.computer && !$0.state.isDisconnected }
            self.init(names: rows.map(\.name), selected: rows.firstIndex { $0.id == store.currentID }, computer: rows.first?.computer ?? "")
        }
    }

    /// Whether Settings says whose each setting is. With one assistant there
    /// is nothing to tell apart.
    @MainActor
    static func several(_ store: AppStore) -> Bool {
        store.assistants.filter { !$0.state.isDisconnected }.count > 1 || SettingsReach(store) != nil
    }

    var computer: String {
        switch self {
        case .all(_, let computer), .only(_, _, _, let computer): return computer
        }
    }

    var words: String {
        switch self {
        case .all(let count, let computer):
            return String(format: count == 2 ? L("Changes here also apply to the other assistant on %@, unless it has its own setting.")
                          : L("Changes here also apply to the other assistants on %@, except those with their own setting."), computer)
        case .only(let name, let first, _, _):
            return String(format: L("Changes here apply only to %1$@, which keeps its own setting from then on. To change the shared one, open the settings of %2$@."), name, first)
        }
    }

    /// For what the computer has only once (its update notices).
    var everyone: String {
        switch self {
        case .all(let count, let computer), .only(_, _, let count, let computer):
            return count == 2 ? String(format: L("Affects both assistants on %@."), computer)
                : String(format: L("Affects all %1$d assistants on %2$@."), count, computer)
        }
    }
}
