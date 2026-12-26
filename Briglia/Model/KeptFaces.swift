import Foundation

/// The name and picture each assistant last had in its computer's list. They
/// are only for a chat whose assistant no list has any more. For every other
/// chat the list says them.
struct KeptFaces {
    static let key = "keptFaces"
    private let defaults: UserDefaults?
    /// By assistant: its name and its character.
    private var faces: [String: [String]]
    private var stored: [String: [String]]
    private var gone = Set<String>()

    init(_ defaults: UserDefaults?) {
        self.defaults = defaults
        stored = defaults?.dictionary(forKey: Self.key) as? [String: [String]] ?? [:]
        faces = stored
    }

    /// `complete`: everything could be read, so a chat that isn't among
    /// `rows` was erased, and its name goes with it. Should it be back later
    /// in this run, so is its name.
    mutating func note(_ computers: [AssistantPanel.Computer], rows: [Assistant], complete: Bool) {
        for member in computers.flatMap(\.members) {
            if let id = member.target?.assistant { faces[id] = [member.name, member.character] }
        }
        let here = Set(rows.map(\.id))
        gone = (complete ? Set(faces.keys) : gone).subtracting(here)
        let next = faces.filter { !gone.contains($0.key) }
        guard next != stored else { return }
        stored = next
        defaults?.set(next, forKey: Self.key)
    }

    /// A chat that is still connected although the lists that are there don't
    /// have it, as in the first seconds after a deletion, says its own name.
    func apply(to row: inout Assistant, lists: [AssistantPanel.Computer]) {
        let unlisted = !lists.isEmpty && !lists.contains { $0.members.contains { $0.target?.assistant == row.id } }
        guard row.state.isDisconnected || unlisted, let face = faces[row.id], face.count == 2 else { return }
        if row.state.isDisconnected { row.name = face[0] }
        row.portrait = AssistantPanel.Portrait(rawValue: face[1])
    }
}
