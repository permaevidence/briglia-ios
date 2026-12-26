import BrigliaLink
import Foundation
import os

/// A connection that can be ended for "Remove this computer".
protocol ComputerRemovalEndpoint: AssistantLink {
    /// Ends this pairing as "Forget this assistant" does and, with `erase`,
    /// deletes its chat. True: nothing of it is left to do. It can be asked
    /// again at any time, and never touches a pairing made since.
    @MainActor func remove(assistant: String, pairing: String, erase: Bool) async -> Bool
}

/// "Remove this computer": the assistants that are still to be forgotten,
/// in a small file, and the work that goes through it one by one.
///
/// Each assistant is forgotten by its own connection, which keeps its own
/// record of what it owes (the farewell, the erase). This list only
/// remembers which ones are still to be asked: when the app is closed in
/// the middle, the next ordinary start goes on from it. It is never a
/// reason not to open the app, or a chat.
final class ComputerRemovals {
    struct Member: Codable, Hashable {
        let assistant: String
        /// This phone's key in the pairing. A later pairing has another one.
        let pairing: String
        /// What the user chose for this very chat.
        var erase: Bool

        init(_ target: AssistantLinkRouter.Target, erase: Bool) {
            assistant = target.assistant
            pairing = target.pairing
            self.erase = erase
        }

        func same(_ other: Member) -> Bool { assistant == other.assistant && pairing == other.pairing }
    }

    struct Entry: Codable, Equatable {
        /// The computer's key is its main assistant's.
        let computer: String
        var members: [Member]
        var main: Member? { members.first { $0.assistant == computer } }
    }

    enum Outcome { case refused, removed, unfinished }

    private static let log = Logger(subsystem: "com.permaevidence.briglia", category: "removal")
    private let file: URL?
    private(set) var entries: [Entry] = []
    /// False only while the file is there and cannot be read.
    private(set) var known = false
    private var saved = true
    /// Asked once each time the app comes to the front, or the user asks.
    private var tried: Set<Member> = []
    private var running: Task<Void, Never>?

    init(file: URL?) {
        self.file = file
        load()
    }

    var offered: Bool { file != nil && known }

    /// Still to be forgotten: an assistant or, by its main's key, a computer.
    func contains(_ id: String) -> Bool {
        entries.contains { $0.members.contains { $0.assistant == id } }
    }

    /// A new scan of its code has to wait: the removal is at work, or only
    /// lets an assistant answer that was on its way. One that can't be
    /// finished now doesn't keep the user waiting. After the scan, what it
    /// left stays (see `advance`).
    func isAtWork(on id: String, _ router: AssistantLinkRouter) -> Bool {
        guard let member = entries.flatMap(\.members).first(where: { $0.assistant == id }) else { return false }
        return running != nil || !router.mayHold(id) && !tried.contains(member)
    }

    private func load() {
        guard let file else { known = true; return }
        try? DurableFile.removeAbandoned(beside: file)
        guard let stored = read(file) else { return }
        entries = stored
        known = true
    }

    /// Nil: not now. A file that is no list holds nothing to go on with.
    private func read(_ file: URL) -> [Entry]? {
        switch DurableFile.read(file) {
        case .absent: return []
        case .unreadable: return nil
        case .value(let bytes):
            if let list = try? JSONDecoder().decode([Entry].self, from: Data(bytes)) { return list }
            Self.log.error("the list of a removal is not one")
            return []
        }
    }

    private func save() {
        guard let file else { return }
        do {
            if entries.isEmpty {
                try DurableFile.remove(file)
            } else {
                try DurableFile.write(Array(JSONEncoder().encode(entries)), to: file)
            }
            saved = true
        } catch {
            // The next start would ask again for what is done already, and
            // find nothing left to do.
            Self.log.error("the list of a removal could not be saved")
            saved = false
        }
    }

    /// The user confirmed. Nothing is forgotten before the list is saved.
    @MainActor
    func start(_ computer: LinkPublicKey, erase: Bool, in router: AssistantLinkRouter) async -> Outcome {
        let members = router.members(of: computer).map { Member($0, erase: erase) }
        // While it is not known whether its main is connected, the computer
        // would come back with it.
        guard offered, let file, !members.isEmpty, router.removalLink(for: computer.hex) != nil,
              router.pairingID(for: computer.hex) == members.first(where: { $0.assistant == computer.hex })?.pairing
        else { return .refused }
        let before = entries
        // What an earlier request left and this question did not show keeps
        // the choice made for it then.
        let earlier = entries.first { $0.computer == computer.hex }?.members ?? []
        let entry = Entry(computer: computer.hex,
                          members: members + earlier.filter { old in !members.contains { $0.same(old) } })
        entries.removeAll { $0.computer == computer.hex }
        entries.append(entry)
        save()
        // A failed save can have reached the disk. Only a list that is
        // certainly the old one takes the request back.
        if !saved, let stored = read(file), stored != entries {
            entries = before
            return .refused
        }
        tried.subtract(entry.members)
        router.removalsChanged()
        advance(router)
        await running?.value
        return entries.contains { $0.computer == computer.hex } ? .unfinished : .removed
    }

    /// The app is in front again.
    @MainActor
    func retry(_ router: AssistantLinkRouter) {
        tried = []
        if !saved { save() }
        advance(router)
    }

    /// The user ended this pairing by itself, which keeps its chat.
    func keepChat(of target: AssistantLinkRouter.Target) {
        let before = entries
        let member = Member(target, erase: true)
        for entry in entries.indices {
            for index in entries[entry].members.indices where entries[entry].members[index] == member {
                entries[entry].members[index].erase = false
            }
        }
        if entries != before { save() }
    }

    /// Goes on with what can be done now. Called at every change of a
    /// connection: one that is not ready yet has its turn when it is.
    @MainActor
    func advance(_ router: AssistantLinkRouter) {
        if !known {
            load()
            if known { router.removalsChanged() }
        }
        // The user scanned the computer's code again since: what is not
        // removed by now stays.
        let back = entries.filter { entry in
            router.pairingID(for: entry.computer).map { $0 != entry.main?.pairing } ?? false
        }
        if !back.isEmpty {
            entries.removeAll { back.contains($0) }
            save()
            router.removalsChanged()
        }
        guard running == nil, next(router) != nil else { return }
        running = Task { @MainActor in
            while let (computer, member, link) = next(router) {
                tried.insert(member)
                if await router.remove(member, through: link) { finished(member, of: computer, in: router) }
            }
            running = nil
            // A scan may have waited for this.
            router.onChange?()
        }
    }

    @MainActor
    private func next(_ router: AssistantLinkRouter) -> (String, Member, ComputerRemovalEndpoint)? {
        func turn(_ member: Member) -> ComputerRemovalEndpoint? {
            tried.contains(member) ? nil : router.removalLink(for: member.assistant)
        }
        for index in entries.indices {
            let computer = entries[index].computer
            if let main = entries[index].main, router.pairingID(for: computer) == main.pairing,
               let key = try? LinkPublicKey(hex: computer) {
                // One that was already on its way when the user confirmed.
                // The question did not show its chat, so that is kept.
                let listed = entries[index].members
                let late = router.members(of: key).map { Member($0, erase: false) }
                    .filter { new in !tried.contains(new) && !listed.contains { $0.same(new) } }
                if !late.isEmpty {
                    entries[index].members += late
                    save()
                }
            }
            for member in entries[index].members where member.assistant != computer {
                if let link = turn(member) { return (computer, member, link) }
            }
            // The main comes last: while it is connected it still says which
            // assistants belong to it, also one that is on its way.
            if let main = entries[index].main, !router.isEnrolling, let link = turn(main) { return (computer, main, link) }
        }
        return nil
    }

    @MainActor
    private func finished(_ member: Member, of computer: String, in router: AssistantLinkRouter) {
        guard let index = entries.firstIndex(where: { $0.computer == computer }) else { return }
        // Not one whose choice the user changed meanwhile: that is asked again.
        entries[index].members.removeAll { $0 == member }
        if entries[index].members.isEmpty { entries.remove(at: index) }
        save()
        router.removalsChanged()
    }
}

extension AssistantLinkRouter {
    /// The computer of a connected assistant, as it once said itself: also
    /// known while the computer is off. Nil: not offered.
    @MainActor
    func removableComputer(of id: String) -> LinkPublicKey? {
        guard removals.offered, capture(id) != nil else { return nil }
        return assistantOperations(for: id)?.computer
    }

    /// The connected assistants of a computer. One that says it belongs to
    /// another computer is never among them.
    @MainActor
    func members(of computer: LinkPublicKey) -> [Target] {
        let directory = assistantOperations(for: computer.hex)?.displayed.directory
        let listed = directory?.computer == computer ? Set(directory?.entries.compactMap { $0.identity.key?.hex } ?? []) : []
        return assistants.compactMap { row in
            guard let target = capture(row.id) else { return nil }
            let own = assistantOperations(for: row.id)?.computer
            guard own == computer || own == nil && (row.id == computer.hex || listed.contains(row.id)) else { return nil }
            return target
        }
    }
}
