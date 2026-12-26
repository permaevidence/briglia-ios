import BrigliaLink
import Foundation

/// What a "New message" alert carries so that a tap opens the right chat: a
/// random value that means nothing to anyone but this phone.
struct PushRoute: Equatable, Hashable, Sendable {
    let hex: String

    init?(_ text: String) {
        guard text.utf8.count == 32, text.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        hex = text
    }
}

/// The routes of this phone: one per assistant, made at random when first
/// needed and the same from then on, in one small file. The file says which
/// assistant a route stands for; nothing else does. An assistant keeps its
/// route when it is no longer connected, as the phone keeps its chat.
final class PushRoutes: @unchecked Sendable {
    /// The app's own, shared by all its links.
    static let application = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                           appropriateFor: nil, create: true))
        .map { PushRoutes(directory: $0.appendingPathComponent("Push", isDirectory: true)) }

    struct Unreadable: Error {}

    private let directory: URL
    private var url: URL { directory.appendingPathComponent("routes.json") }
    private let lock = NSLock()
    /// Route by assistant (its public key), once the file was read.
    private var known: [String: String]?

    init(directory: URL) { self.directory = directory }

    /// nil: the file cannot be read or written just now.
    func route(for assistant: String) -> PushRoute? {
        lock.withLock {
            guard var routes = try? read() else { return nil }
            if let route = routes[assistant].flatMap(PushRoute.init) { return route }
            var entropy = SystemEntropy()
            guard let route = PushRoute(LinkHex.encode(entropy.nextBytes(16))) else { return nil }
            routes[assistant] = route.hex
            do {
                try DurableFile.prepareDirectory(directory)
                try DurableFile.write(Array(try JSONEncoder().encode(routes)), to: url)
            } catch {
                known = nil
                return nil
            }
            known = routes
            return route
        }
    }

    /// The assistant a tapped alert is from; nil when no route of this phone is that one.
    func assistant(for route: PushRoute) throws -> String? {
        try lock.withLock { try read().first { $0.value == route.hex }?.key }
    }

    private func read() throws -> [String: String] {
        if let known { return known }
        let routes: [String: String]
        switch DurableFile.read(url) {
        case .absent: routes = [:]
        case .unreadable: throw Unreadable()
        // A damaged file says nothing: the routes are made again.
        case .value(let bytes): routes = (try? JSONDecoder().decode([String: String].self, from: Data(bytes))) ?? [:]
        }
        known = routes
        return routes
    }
}

/// Asks the computer, once in a session, whether it takes a route with the
/// push address: an older one would refuse the whole registration.
struct PushRouteDiscovery {
    private var request: ControlMessage?
    private var attempts = 0
    private var deadline: Int64 = 0
    private(set) var finished = false
    private(set) var supported = false

    /// The first question has no answer yet. The registration waits for it
    /// (ten seconds at most), so that one registration is enough.
    var awaited: Bool { !finished && attempts <= 1 }

    mutating func next(now: Int64) -> ControlMessage? {
        guard !finished, now >= deadline else { return nil }
        request = nil
        guard attempts < 3 else { finished = true; return nil }
        attempts += 1
        deadline = now + Int64(attempts) * 10_000
        request = try? AssistantDiscovery.pushRouteRequest(id: "pr." + UUID().uuidString)
        return request
    }

    mutating func take(_ message: ControlMessage, now: Int64) {
        guard !finished, let request, now < deadline, let asked = request.requestID,
              let id = message.requestID, LinkText.same(asked, id) else { return }
        self.request = nil
        finished = true
        supported = (try? AssistantDiscovery.supportsPushRoute(in: message, for: request)) == true
    }
}
