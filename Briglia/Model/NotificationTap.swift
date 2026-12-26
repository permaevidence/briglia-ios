import Foundation

/// The tap on a "New message" alert: it opens the chat of the assistant the
/// alert is from, also of one that is no longer connected (read-only). The
/// tap can come before the phone knows its chats, when it is what starts the
/// app: it is kept until then. An alert without a route of this phone opens
/// the app where it was.
@MainActor
final class NotificationTap {
    static let shared = NotificationTap(routes: PushRoutes.application)
    /// Later than this, the user is doing something else in the app.
    static let patience: Duration = .seconds(30)

    private let routes: PushRoutes?
    private weak var store: AppStore?
    private var waiting: (route: PushRoute, at: ContinuousClock.Instant)?

    init(routes: PushRoutes?) { self.routes = routes }

    /// A tap still looks for its chat.
    var isWaiting: Bool { waiting != nil }

    func follow(_ store: AppStore) {
        self.store = store
        store.onReload = { [weak self] in self?.settle() }
        settle()
    }

    /// The newest tap counts.
    func tapped(_ route: PushRoute?, at time: ContinuousClock.Instant = ContinuousClock().now) {
        waiting = route.map { ($0, time) }
        settle()
    }

    private func settle() {
        guard let store, let routes, let tap = waiting else { return }
        // A chat the user chose after the tap stays.
        let moved = store.lastNavigation.map { $0 > tap.at } ?? false
        guard !moved, tap.at.duration(to: ContinuousClock().now) < Self.patience else { waiting = nil; return }
        let assistant: String?
        // A file that cannot be read just now says nothing: asked again.
        do { assistant = try routes.assistant(for: tap.route) } catch { return }
        if let assistant, let chat = store.captureChat(assistant) {
            waiting = nil
            store.selectChat(chat, alert: true)
        } else if assistant == nil || store.stateKnown {
            waiting = nil
        }
    }
}
