import Foundation

/// One table per AppStore. A place is a short-lived handle for an exact
/// route, including the endpoint token held by the router. Even a removed
/// row that returns with identical wire IDs gets a fresh handle.
final class ChatSessions {
    private struct Identity: Equatable {
        let pairing: String?
        let chat: String?
        let generation: Int
        let disconnected: Bool
        let route: AssistantLinkRouter.Target?
    }

    private final class Session {
        let identity: Identity
        let target: AssistantTarget
        let updateScope: String
        var incoming: Set<UUID>?
        var unread = Set<UUID>()

        init(_ id: String, _ identity: Identity, previousScope: String?) {
            self.identity = identity
            let place = UUID().uuidString
            target = AssistantTarget(assistant: id, pairing: identity.pairing,
                                     chat: identity.chat, place: place)
            // Preserve the single-link baseline across launches. A local
            // deletion or reuse of the very same wire key in this run must
            // not inherit a previous session's version notice or dismissal.
            let scope = identity.chat.map { id + "|" + $0 } ?? id
            updateScope = identity.generation == 0 && scope != previousScope ? scope : place
        }
    }

    private let link: AssistantLink
    private var sessions: [String: Session] = [:]
    private var lastUpdateScope: [String: String] = [:]
    /// What was not read yet outlives the app, which iOS ends whenever it
    /// likes: the ids of those messages, by assistant.
    private static let unreadKey = "unreadMessages"
    private let defaults: UserDefaults?
    private var savedUnread: [String: [String]]

    func updateScope(for id: String) -> String? { sessions[id]?.updateScope }

    init(_ link: AssistantLink, defaults: UserDefaults? = nil) {
        self.link = link
        self.defaults = defaults
        savedUnread = defaults?.dictionary(forKey: Self.unreadKey) as? [String: [String]] ?? [:]
    }

    private func stillUnread(_ incoming: Set<UUID>, of id: String) -> Set<UUID> {
        incoming.intersection(savedUnread[id, default: []].compactMap(UUID.init(uuidString:)))
    }

    private func saveUnread(_ unread: Set<UUID>, of id: String) {
        let ids = unread.map(\.uuidString).sorted()
        guard savedUnread[id, default: []] != ids else { return }
        savedUnread[id] = ids.isEmpty ? nil : ids
        defaults?.set(savedUnread, forKey: Self.unreadKey)
    }

    /// Also validate at the point of use. A child can have changed since
    /// the last UI report. A failure in a different slot is irrelevant.
    func capture(_ id: String) -> AssistantTarget? {
        guard let session = sessions[id] else { return nil }
        return resolve(id, disconnected: session.identity.disconnected)?.target
    }

    private func resolve(_ id: String, disconnected: Bool) -> Session? {
        let route = (link as? AssistantLinkRouter)?.capture(id)
        if link is AssistantLinkRouter {
            guard disconnected || route != nil else {
                sessions[id] = nil
                return nil
            }
        } else if !link.stateKnown {
            sessions[id] = nil
            return nil
        }
        let identity = Identity(pairing: route?.pairing ?? link.pairingID(for: id),
                                chat: route?.chat ?? link.chatID(for: id),
                                generation: route?.generation ?? link.composerGeneration(for: id),
                                disconnected: disconnected, route: route)
        if let old = sessions[id], old.identity == identity { return old }
        let next = Session(id, identity, previousScope: lastUpdateScope[id])
        if let chat = identity.chat { lastUpdateScope[id] = id + "|" + chat }
        sessions[id] = next
        return next
    }

    func active(_ target: AssistantTarget?) -> Bool {
        guard let target, capture(target.assistant) == target else { return false }
        return sessions[target.assistant]?.identity.disconnected == false
    }

    func active(place: String) -> AssistantTarget? {
        guard let session = sessions.values.first(where: { $0.target.place == place }),
              active(session.target) else { return nil }
        return session.target
    }

    private func incomingIDs(_ id: String) -> Set<UUID> {
        Set(link.messages(for: id).lazy.filter {
            $0.sender == .assistant && $0.origin != .notice
        }.map(\.id))
    }

    func rows(selected: String) -> [Assistant] {
        let rows = link.assistants
        let counts = Dictionary(grouping: rows, by: \.id)
        sessions = sessions.filter { counts[$0.key]?.count == 1 }
        return rows.compactMap { row in
            guard counts[row.id]?.count == 1,
                  let session = resolve(row.id, disconnected: row.state.isDisconnected) else { return nil }
            var result = row
            result.chatTarget = session.target
            // Live hosts currently supply no unread count. Count new
            // incoming rows only after a baseline, never a restored shelf,
            // a mirrored send, or a delivery/status change. Avoid reading
            // the visible history again on every keystroke.
            if link is AssistantLinkRouter, !row.state.isDisconnected, row.id != selected {
                let incoming = incomingIDs(row.id)
                if let previous = session.incoming {
                    session.unread.formIntersection(incoming)
                    session.unread.formUnion(incoming.subtracting(previous))
                } else {
                    session.unread = stillUnread(incoming, of: row.id)
                }
                session.incoming = incoming
                saveUnread(session.unread, of: row.id)
                result.unread = max(row.unread, session.unread.count)
            }
            return result
        }
    }

    /// Seed the old chat at the moment of leaving it, including messages
    /// received since the last redraw. Only an explicit read clears a badge.
    func leave(_ id: String) {
        guard link is AssistantLinkRouter, let session = sessions[id],
              !session.identity.disconnected else { return }
        let incoming = incomingIDs(id)
        if session.incoming == nil { session.unread = stillUnread(incoming, of: id) }
        session.incoming = incoming
    }

    func read(_ id: String) {
        sessions[id]?.unread.removeAll()
        saveUnread([], of: id)
    }
}
