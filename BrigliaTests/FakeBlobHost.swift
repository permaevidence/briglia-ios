import BrigliaLink
import Foundation
import Network

/// A Blossom file host on 127.0.0.1, for the tests and nothing else (the
/// CLI's `FakeBlobHost` at `2ad57185`, the phone's side): `PUT /upload`,
/// `GET /<sha256>`, `DELETE /<sha256>`, HTTP/1.1, one request per
/// connection. It never reaches anything; the app's network guard refuses
/// any address that is not loopback anyway.
final class FakeBlobHost: @unchecked Sendable {
    enum Fault: Sendable, Equatable {
        /// 404 for every GET.
        case gone
        /// 500 for every request.
        case broken
        /// A 302 to another place (a client that follows it is wrong).
        case redirect
        /// The stored bytes with one byte changed.
        case corrupt
        /// The body sent chunked.
        case chunked
        /// Uploads refused (403).
        case refuseUploads
        /// Uploads refused as too large (413).
        case tooLarge
        /// Requests are answered only once `release()` is called.
        case held
        /// (Slice 5, round 4) only requests whose path contains this text are
        /// held until `release()`; the others are answered.
        case heldPath(String)
    }

    private let lock = NSLock()
    private var listener: NWListener?
    private var blobs: [String: [UInt8]] = [:]
    /// Every upload ever accepted, also after its deletion.
    private var uploads: [String: [UInt8]] = [:]
    private var currentFaults: [Fault] = []
    private var heldWork: [() -> Void] = []
    private(set) var port: UInt16 = 0
    /// Every request, as "METHOD path" (and whether it carried an
    /// authorization header).
    private var log: [(line: String, authorized: Bool)] = []

    var base: String { "http://127.0.0.1:\(port)" }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: DispatchQueue(label: "fake-blob-host"))
        _ = ready.wait(timeout: .now() + 5)
        port = listener.port?.rawValue ?? 0
    }

    deinit { listener?.cancel() }

    func set(_ faults: [Fault]) { lock.withLock { currentFaults = faults } }
    func put(_ bytes: [UInt8]) -> String {
        let sha = BlobCipher.sha256Hex(bytes)
        lock.withLock { blobs[sha] = bytes }
        return base + "/" + sha
    }
    func has(_ sha: String) -> Bool { lock.withLock { blobs[sha] != nil } }
    func stored(_ sha: String) -> [UInt8]? { lock.withLock { blobs[sha] } }
    func uploaded(_ sha: String) -> [UInt8]? { lock.withLock { uploads[sha] } }
    var requests: [String] { lock.withLock { log.map(\.line) } }
    /// (Round 1, Codex's note) only that every PUT and DELETE carried an
    /// `Authorization: Nostr …` header: the event's signature, signer and
    /// expiry are not checked here (the phone's BlossomAuth is BrigliaLink's,
    /// checked by its own self-check).
    var everyWriteCarriedANostrHeader: Bool { lock.withLock { log.filter { !$0.line.hasPrefix("GET") }.allSatisfy(\.authorized) } }
    var count: Int { lock.withLock { blobs.count } }
    func release() {
        let work = lock.withLock { () -> [() -> Void] in
            currentFaults.removeAll { if case .heldPath = $0 { return true }; return $0 == .held }
            defer { heldWork = [] }
            return heldWork
        }
        for item in work { item() }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: DispatchQueue(label: "fake-blob-host.connection"))
        read(connection, into: [])
    }

    private func read(_ connection: NWConnection, into received: [UInt8]) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buffer = received
            if let data { buffer += [UInt8](data) }
            if let request = Self.request(buffer) {
                self.answer(request, on: connection)
            } else if complete || error != nil {
                connection.cancel()
            } else {
                self.read(connection, into: buffer)
            }
        }
    }

    private struct Request {
        var method: String
        var path: String
        var headers: [String: String]
        var body: [UInt8]
    }

    private static func request(_ bytes: [UInt8]) -> Request? {
        let marker: [UInt8] = [13, 10, 13, 10]
        guard bytes.count >= 4, let end = (0...(bytes.count - 4)).first(where: { Array(bytes[$0..<($0 + 4)]) == marker }) else { return nil }
        guard let head = String(bytes: bytes[0..<end], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = end + 4
        guard bytes.count >= bodyStart + length else { return nil }
        return Request(method: String(first[0]), path: String(first[1]), headers: headers, body: Array(bytes[bodyStart..<(bodyStart + length)]))
    }

    private func answer(_ request: Request, on connection: NWConnection) {
        let faults = lock.withLock { () -> [Fault] in
            log.append(("\(request.method) \(request.path)", request.headers["authorization"]?.hasPrefix("Nostr ") == true))
            return currentFaults
        }
        let respond: () -> Void = { [weak self] in
            guard let self else { return }
            let (status, headers, body, chunked) = self.response(request, faults: faults)
            var head = "HTTP/1.1 \(status) X\r\nConnection: close\r\n"
            for (name, value) in headers { head += "\(name): \(value)\r\n" }
            var bytes: [UInt8]
            if chunked {
                head += "Transfer-Encoding: chunked\r\n\r\n"
                bytes = Array(head.utf8)
                var index = 0
                while index < body.count {
                    let piece = body[index..<min(body.count, index + 1000)]
                    bytes += Array((String(piece.count, radix: 16) + "\r\n").utf8) + piece + [13, 10]
                    index += 1000
                }
                bytes += Array("0\r\n\r\n".utf8)
            } else {
                head += "Content-Length: \(body.count)\r\n\r\n"
                bytes = Array(head.utf8) + body
            }
            connection.send(content: Data(bytes), completion: .contentProcessed { _ in connection.cancel() })
        }
        let heldHere = faults.contains { if case .heldPath(let part) = $0 { return request.path.contains(part) }; return false }
        if faults.contains(.held) || heldHere {
            lock.withLock { heldWork.append(respond) }
        } else {
            respond()
        }
    }

    private func response(_ request: Request, faults: [Fault]) -> (Int, [(String, String)], [UInt8], Bool) {
        if faults.contains(.broken) { return (500, [], [], false) }
        if faults.contains(.redirect) { return (302, [("Location", "https://example.invalid/elsewhere")], [], false) }
        switch request.method {
        case "PUT" where request.path == "/upload":
            guard request.headers["authorization"]?.hasPrefix("Nostr ") == true else { return (401, [], [], false) }
            if faults.contains(.refuseUploads) { return (403, [], [], false) }
            if faults.contains(.tooLarge) { return (413, [], [], false) }
            let sha = BlobCipher.sha256Hex(request.body)
            guard request.headers["x-sha-256"].map({ $0.lowercased() == sha }) ?? true else { return (400, [], [], false) }
            lock.withLock {
                blobs[sha] = request.body
                uploads[sha] = request.body
            }
            let descriptor = #"{"sha256":"\#(sha)","size":\#(request.body.count),"url":"\#(base)/\#(sha)"}"#
            return (200, [("Content-Type", "application/json")], Array(descriptor.utf8), false)
        case "GET":
            if faults.contains(.gone) { return (404, [], [], false) }
            let sha = String(request.path.dropFirst())
            guard var bytes = lock.withLock({ blobs[sha] }) else { return (404, [], [], false) }
            if faults.contains(.corrupt), !bytes.isEmpty { bytes[0] ^= 0xff }
            return (200, [("Content-Type", "application/octet-stream")], bytes, faults.contains(.chunked))
        case "DELETE":
            guard request.headers["authorization"]?.hasPrefix("Nostr ") == true else { return (401, [], [], false) }
            let sha = String(request.path.dropFirst())
            let had = lock.withLock { blobs.removeValue(forKey: sha) != nil }
            return (had ? 200 : 404, [], [], false)
        default:
            return (405, [], [], false)
        }
    }
}
