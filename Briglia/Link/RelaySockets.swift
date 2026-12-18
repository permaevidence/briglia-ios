import BrigliaLink
import Foundation

/// What one connection to a relay tells its owner, in order.
enum SocketEvent: Sendable {
    /// The WebSocket is open.
    case opened
    /// One text frame.
    case text([UInt8])
    /// The answer to a ping.
    case pong
    /// The connection is over (it failed, or either side closed it). Last.
    case closed
}

/// One connection attempt to one relay. Nothing here blocks.
protocol RelaySocket: AnyObject {
    func send(_ frame: String)
    func ping()
    /// Ends the connection. Idempotent. No event is owed afterwards.
    func close()
    /// Reads on, after `deliver` answered a frame with `false`. It does
    /// nothing to a socket that is reading or closed.
    func resume()
}

/// Opens connections. `deliver` may be called from any thread; the events
/// of one socket come in order.
///
/// `deliver` answers whether the socket may read on. `false` in answer to
/// a `.text` means "no more frames until `resume`": the socket leaves what
/// the relay sends where it is (in the system's buffers, and from there
/// the relay is slowed down by the connection itself). What `deliver`
/// answers to anything else is ignored: that a connection opened or ended
/// is always delivered.
protocol RelaySocketFactory: Sendable {
    func open(_ address: RelayAddress, deliver: @escaping @Sendable (SocketEvent) -> Bool) -> RelaySocket
}

/// Which relay addresses this build may dial (plan §9.2): `wss://` only,
/// with the system's full certificate and host-name checks, which
/// `URLSession` applies and the app never turns off. `ws://` is accepted
/// for the loopback interface alone, and only in a debug build (the fake
/// relay of the tests).
enum RelayDialRule {
    /// Whether this is a debug build. The one place that says so: what a
    /// release build does with an address is the same code with `false`
    /// here, and the tests run it with both.
    #if DEBUG
    static let debugBuild = true
    #else
    static let debugBuild = false
    #endif

    static func admits(_ address: RelayAddress, debugBuild: Bool = RelayDialRule.debugBuild) -> Bool {
        if address.secure { return true }
        return debugBuild && (address.host == "127.0.0.1" || address.host == "localhost")
    }

    static func url(of address: RelayAddress) -> URL? {
        URL(string: (address.secure ? "wss://" : "ws://") + address.host + ":" + String(address.port) + address.resource)
    }
}

/// `URLSessionWebSocketTask` as a relay socket (plan §9.2). One session per
/// connection, with a serial delegate queue, so the events of a connection
/// are in order and end with the connection.
final class URLSessionRelaySocket: NSObject, RelaySocket, URLSessionWebSocketDelegate, @unchecked Sendable {
    /// One frame from a relay is at most this long (the CLI's limit,
    /// `RelayWire.maximumFrameBytes`): a longer one ends the connection.
    static let maximumFrameBytes = 65_536

    private let deliver: @Sendable (SocketEvent) -> Bool
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var finished = false
    private var reading = ReadSwitch()

    init(url: URL, deliver: @escaping @Sendable (SocketEvent) -> Bool) {
        self.deliver = deliver
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        // The opening is timed by the hub (`connectTimeout`), and an open
        // connection is kept alive by the hub's ping every 30 s: the
        // session's own idle timeout stays at the system's 60 s.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = URLSessionRelaySocket.maximumFrameBytes
        self.session = session
        self.task = task
        task.resume()
    }

    /// Reports the end once, and lets the session go.
    private func finish(report: Bool) {
        lock.lock()
        let already = finished
        finished = true
        let session = self.session
        let task = self.task
        self.session = nil
        self.task = nil
        lock.unlock()
        guard !already else { return }
        task?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        if report { _ = deliver(.closed) }
    }

    private var current: URLSessionWebSocketTask? {
        lock.lock()
        defer { lock.unlock() }
        return finished ? nil : task
    }

    private func listen() {
        current?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(.string(let text)):
                // The next frame is asked for only when the owner has
                // answered this one with "go on" (or has said so since).
                self.lock.lock()
                self.reading.delivering()
                self.lock.unlock()
                let more = self.deliver(.text(Array(text.utf8)))
                self.lock.lock()
                let go = self.reading.delivered(more: more)
                self.lock.unlock()
                if go { self.listen() }
            case .success:
                // A binary frame is not the protocol's.
                self.finish(report: true)
            case .failure:
                self.finish(report: true)
            }
        }
    }

    func send(_ frame: String) {
        current?.send(.string(frame)) { [weak self] error in
            if error != nil { self?.finish(report: true) }
        }
    }

    func ping() {
        current?.sendPing { [weak self] error in
            guard let self else { return }
            guard error == nil else { return self.finish(report: true) }
            // A connection that was closed meanwhile says nothing more.
            guard self.current != nil else { return }
            _ = self.deliver(.pong)
        }
    }

    func resume() {
        lock.lock()
        let go = reading.resume()
        lock.unlock()
        if go { listen() }
    }

    func close() {
        finish(report: false)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        guard current != nil else { return }
        _ = deliver(.opened)
        listen()
    }

    func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        finish(report: true)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(report: true)
    }
}

struct URLSessionRelaySocketFactory: RelaySocketFactory {
    func open(_ address: RelayAddress, deliver: @escaping @Sendable (SocketEvent) -> Bool) -> RelaySocket {
        guard RelayDialRule.admits(address), let url = RelayDialRule.url(of: address) else {
            // Never dialled: the owner sees a connection that failed.
            _ = deliver(.closed)
            return NullRelaySocket()
        }
        return URLSessionRelaySocket(url: url, deliver: deliver)
    }
}

final class NullRelaySocket: RelaySocket {
    func send(_ frame: String) {}
    func ping() {}
    func close() {}
    func resume() {}
}
