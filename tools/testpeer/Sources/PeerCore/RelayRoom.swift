import BrigliaLink
import Foundation

/// BrigliaLink's in-memory relay (`FakeRelay`, the one the library's own
/// self-check uses) with its clients' outlets: whoever is attached gets the
/// frames the relay has for it. Not thread-safe: its owner calls it from
/// one queue.
///
/// TEST ONLY. It stores gift wraps in memory until it is let go.
public final class RelayRoom {
    public var relay: FakeRelay
    private var outlets: [Int: (String) -> Void] = [:]
    /// Frames the relay had for clients, in all (for a test's counts).
    public private(set) var delivered = 0

    public init(address: String) {
        relay = FakeRelay(address: address)
    }

    /// A client connected. `outlet` gets every frame the relay sends it.
    public func attach(outlet: @escaping (String) -> Void) -> Int {
        let (client, frames) = relay.attach()
        outlets[client] = outlet
        for frame in frames { outlet(frame) }
        return client
    }

    public func detach(_ client: Int) {
        relay.detach(client)
        outlets[client] = nil
    }

    public var clients: [Int] { outlets.keys.sorted() }

    /// A frame from a client.
    public func receive(_ bytes: [UInt8], from client: Int, now: LinkTime) {
        deliver(relay.received(bytes, from: client, now: now))
    }

    /// The relay serves again everything it ever stored (a relay's replay).
    public func replayEverything() {
        deliver(relay.replayEverything())
    }

    private func deliver(_ deliveries: [FakeRelay.Delivery]) {
        for delivery in deliveries {
            delivered += 1
            outlets[delivery.client]?(delivery.frame)
        }
    }
}
