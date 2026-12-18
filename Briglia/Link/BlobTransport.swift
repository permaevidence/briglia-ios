import BrigliaLink
import Darwin
import Foundation
import Network

// Files of the phone channel (the app's fifth slice; the CLI's stage S10,
// plan §6): where a blob request may go, and one HTTP/1.1 exchange with a
// blob host. The rules are the CLI's (`BlobEndpoint`, `BlobAddress` in its
// `BlobTransport.swift` at `2ad57185`, copied); the transport is the app's
// own, on Network.framework (no URLSession: it follows redirects and looks a
// name up again after any check of ours).

/// Where one blob request goes.
///
/// - **Production:** `https://` only, the address's own host and port, the
///   certificate verified against the system trust store for the host name,
///   no redirect is ever followed (`BlobHTTP` does not read `Location`). No
///   user information, no fragment.
/// - **No private address, literal or resolved.** A host that is an IP
///   literal in a loopback, private, shared, link-local, multicast, reserved
///   or unspecified range is refused before anything is dialled. A host name
///   is resolved here, every address of the answer is checked the same way,
///   and the connection goes to the checked address itself (the TLS name
///   stays the host name): a second lookup cannot change what is dialled.
/// - **The test seam** (`init(loopback:)`): `http://127.0.0.1:<port>` or
///   `http://localhost:<port>` only, never a name lookup. Only the tests and
///   the laboratory configure it (`BlobConfiguration`).
struct BlobEndpoint: Sendable, Equatable {
    enum Refusal: Error, Equatable, Sendable {
        case notAnAddress
        /// `http://` in production.
        case plaintext
        /// A literal address in a forbidden range.
        case forbiddenAddress
        /// The loopback seam was given another host, or `https://`.
        case notLoopback
    }

    let host: String
    let port: Int
    /// The path and query, from the first `/` (at least `/`).
    let path: String
    let usesTLS: Bool
    /// The base a host list stores: scheme, host and port.
    var base: String { (usesTLS ? "https://" : "http://") + hostPart + (port == (usesTLS ? 443 : 80) ? "" : ":\(port)") }
    var url: String { base + path }
    private var hostPart: String { host.contains(":") ? "[\(host)]" : host }

    private init(host: String, port: Int, path: String, usesTLS: Bool) {
        self.host = host
        self.port = port
        self.path = path
        self.usesTLS = usesTLS
    }

    /// Production: `https://` only, no forbidden literal address.
    init(url text: String) throws {
        let parts = try BlobEndpoint.split(text)
        guard parts.scheme == "https" else { throw parts.scheme == "http" ? Refusal.plaintext : Refusal.notAnAddress }
        if let literal = BlobAddress(literal: parts.host), literal.isForbidden { throw Refusal.forbiddenAddress }
        self.init(host: parts.host, port: parts.port ?? 443, path: parts.path, usesTLS: true)
    }

    /// The fake blob host's seam: `http://127.0.0.1:<port>/…` or `http://localhost:<port>/…`.
    init(loopback text: String) throws {
        let parts = try BlobEndpoint.split(text)
        guard parts.scheme == "http", parts.host == "127.0.0.1" || parts.host == "localhost", let port = parts.port else {
            throw Refusal.notLoopback
        }
        self.init(host: "127.0.0.1", port: port, path: parts.path, usesTLS: false)
    }

    /// The same host with another path.
    func with(path: String) -> BlobEndpoint {
        BlobEndpoint(host: host, port: port, path: path, usesTLS: usesTLS)
    }

    /// A strict split: lower-case scheme, a host of letters, digits, `.`,
    /// `-` (or a bracketed IPv6 literal), an optional port, then the path.
    /// Nothing else: no user information, no fragment, no white space.
    static func split(_ text: String) throws -> (scheme: String, host: String, port: Int?, path: String) {
        let bytes = Array(text.utf8)
        guard bytes.count <= 2_048, bytes.allSatisfy({ $0 > 0x20 && $0 < 0x7f }), !bytes.contains(0x23) else { throw Refusal.notAnAddress }
        guard let separator = text.range(of: "://") else { throw Refusal.notAnAddress }
        let scheme = String(text[text.startIndex..<separator.lowerBound])
        guard scheme == "https" || scheme == "http" else { throw Refusal.notAnAddress }
        let rest = text[separator.upperBound...]
        let authority: Substring
        let path: String
        if let slash = rest.firstIndex(of: "/") {
            authority = rest[rest.startIndex..<slash]
            path = String(rest[slash...])
        } else if let query = rest.firstIndex(of: "?") {
            authority = rest[rest.startIndex..<query]
            path = "/" + String(rest[query...])
        } else {
            authority = rest
            path = "/"
        }
        guard !authority.isEmpty, !authority.contains("@") else { throw Refusal.notAnAddress }
        var host: String
        var portText: Substring?
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { throw Refusal.notAnAddress }
            host = String(authority[authority.index(after: authority.startIndex)..<close])
            let after = authority[authority.index(after: close)...]
            if !after.isEmpty {
                guard after.hasPrefix(":") else { throw Refusal.notAnAddress }
                portText = after.dropFirst()
            }
            guard BlobAddress(literal: host)?.isIPv6 == true else { throw Refusal.notAnAddress }
        } else {
            let pieces = authority.split(separator: ":", omittingEmptySubsequences: false)
            guard pieces.count <= 2 else { throw Refusal.notAnAddress }
            host = String(pieces[0]).lowercased()
            if pieces.count == 2 { portText = pieces[1] }
            guard !host.isEmpty, host.utf8.count <= 253,
                  host.utf8.allSatisfy({ (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2e || $0 == 0x2d }),
                  !host.hasPrefix("."), !host.hasSuffix("."), !host.hasPrefix("-") else { throw Refusal.notAnAddress }
        }
        var port: Int?
        if let portText {
            guard let value = Int(portText), (1...65_535).contains(value), String(value) == portText else { throw Refusal.notAnAddress }
            port = value
        }
        return (scheme, host, port, path)
    }
}

/// One IP address, and whether a blob request may go to it.
struct BlobAddress: Equatable, Sendable {
    let bytes: [UInt8]
    var isIPv6: Bool { bytes.count == 16 }
    var isLoopback: Bool {
        bytes.count == 4 ? bytes[0] == 127 : bytes == Array(repeating: 0, count: 15) + [1]
    }

    init?(literal text: String) {
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            bytes = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, text, &v6) == 1 {
            bytes = withUnsafeBytes(of: &v6) { Array($0) }
        } else {
            return nil
        }
    }

    init(bytes: [UInt8]) { self.bytes = bytes }

    /// Loopback, private, shared (CGNAT), link-local, multicast, reserved or
    /// unspecified: never dialled for a blob (the CLI's rule, word for word).
    var isForbidden: Bool {
        if bytes.count == 4 { return BlobAddress.forbiddenIPv4(bytes) }
        guard bytes.count == 16 else { return true }
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
            return BlobAddress.forbiddenIPv4(Array(bytes[12..<16]))
        }
        if bytes[0..<12].allSatisfy({ $0 == 0 }) { return true }
        if bytes[0] & 0xfe == 0xfc { return true }                     // fc00::/7 unique local
        if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 { return true } // fe80::/10 link-local
        if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0xc0 { return true } // fec0::/10 site-local (deprecated)
        if bytes[0] == 0xff { return true }                            // multicast
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xff && bytes[3] == 0x9b {
            // NAT64 (64:ff9b::/32 compared; the last four bytes read as the
            // embedded IPv4 address, as the CLI does).
            return BlobAddress.forbiddenIPv4(Array(bytes[12..<16]))
        }
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 { return true } // documentation
        return false
    }

    static func forbiddenIPv4(_ b: [UInt8]) -> Bool {
        switch b[0] {
        case 0, 10, 127: return true
        case 100 where b[1] & 0xc0 == 64: return true
        case 169 where b[1] == 254: return true
        case 172 where b[1] & 0xf0 == 16: return true
        case 192 where b[1] == 168: return true
        case 192 where b[1] == 0 && b[2] == 0: return true
        case 198 where b[1] & 0xfe == 18: return true
        case 224...255: return true
        default: return false
        }
    }

    /// The address as Network.framework's host.
    var host: NWEndpoint.Host? {
        if bytes.count == 4 { return IPv4Address(Data(bytes)).map { .ipv4($0) } }
        return IPv6Address(Data(bytes)).map { .ipv6($0) }
    }
}

/// One HTTP/1.1 exchange with a blob host: one request per connection, a
/// deadline over the whole exchange, a cap on the body enforced while it
/// arrives (and from `Content-Length`), and no redirect (a 3xx is a status).
enum BlobHTTP {
    struct Response: Sendable {
        let status: Int
        let headers: [(String, String)]
        let body: [UInt8]

        func header(_ name: String) -> String? {
            headers.first { $0.0.lowercased() == name.lowercased() }?.1
        }
    }

    enum Failure: Error, Equatable, Sendable {
        case refused(BlobEndpoint.Refusal)
        case unresolved
        /// It resolves (also) to an address in a forbidden range.
        case forbiddenResolution
        case connect
        case timeout
        case tooLarge
        /// The connection ended before the answer was complete, or the answer
        /// was not HTTP/1.1.
        case incomplete
        /// The network guard refused it (a test or laboratory process).
        case guarded
    }

    // MARK: The network guard (tests and the laboratory)

    /// When on, no blob request leaves the loopback interface: a host name is
    /// refused and counted before it is looked up, and any address but
    /// loopback is refused and counted just before it would be dialled. On
    /// in every test process (`TestWorld`) and in an app started with
    /// `BRIGLIA_BLOB_GUARD=1` (the laboratory passes it). Off in production,
    /// where nothing sets it.
    nonisolated(unsafe) static var networkGuard = ProcessInfo.processInfo.environment["BRIGLIA_BLOB_GUARD"] == "1"
    private static let guardLock = NSLock()
    nonisolated(unsafe) private static var refusedByGuard = 0
    /// Exchanges the guard refused in this process.
    static var guardRefusals: Int { guardLock.withLock { refusedByGuard } }
    private static func noteGuardRefusal() { guardLock.withLock { refusedByGuard += 1 } }

    /// Test seam: the addresses a host name resolves to, in the place of the
    /// system's resolver (no lookup at all). Never set in production.
    nonisolated(unsafe) static var resolverForTesting: ((String) -> [BlobAddress]?)?

    /// The addresses to dial for an endpoint, every one checked.
    static func addresses(for endpoint: BlobEndpoint) async throws -> [BlobAddress] {
        if let literal = BlobAddress(literal: endpoint.host) {
            // The loopback seam's literal is the only loopback ever dialled.
            if !endpoint.usesTLS, literal.isLoopback { return [literal] }
            guard !literal.isForbidden else { throw Failure.forbiddenResolution }
            return [literal]
        }
        if networkGuard, resolverForTesting == nil {
            noteGuardRefusal()
            throw Failure.guarded
        }
        let found: [BlobAddress]?
        if let resolver = resolverForTesting {
            found = resolver(endpoint.host)
        } else {
            found = await resolve(endpoint.host)
        }
        guard let found, !found.isEmpty else { throw Failure.unresolved }
        guard !found.contains(where: \.isForbidden) else { throw Failure.forbiddenResolution }
        return found
    }

    private static func resolve(_ host: String) async -> [BlobAddress]? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var hints = addrinfo()
                hints.ai_socktype = SOCK_STREAM
                var first: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(host, nil, &hints, &first) == 0, let first else {
                    continuation.resume(returning: nil)
                    return
                }
                defer { freeaddrinfo(first) }
                var found: [BlobAddress] = []
                var cursor: UnsafeMutablePointer<addrinfo>? = first
                while let entry = cursor {
                    if let raw = entry.pointee.ai_addr {
                        if entry.pointee.ai_family == AF_INET {
                            raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                                var copy = pointer.pointee.sin_addr
                                found.append(BlobAddress(bytes: withUnsafeBytes(of: &copy) { Array($0) }))
                            }
                        } else if entry.pointee.ai_family == AF_INET6 {
                            raw.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                                var copy = pointer.pointee.sin6_addr
                                found.append(BlobAddress(bytes: withUnsafeBytes(of: &copy) { Array($0) }))
                            }
                        }
                    }
                    cursor = entry.pointee.ai_next
                }
                continuation.resume(returning: found.isEmpty ? nil : found)
            }
        }
    }

    static func exchange(
        _ method: String, _ endpoint: BlobEndpoint, headers extra: [(String, String)] = [], body: [UInt8]? = nil,
        maximumBody: Int, timeoutSeconds: Int64
    ) async throws -> Response {
        let addresses = try await addresses(for: endpoint)
        var last: Error = Failure.connect
        for address in addresses {
            // The guard's last rule: nothing but loopback is dialled.
            if networkGuard, !address.isLoopback {
                noteGuardRefusal()
                throw Failure.guarded
            }
            do {
                return try await exchange(
                    method, endpoint, address: address, headers: extra, body: body, maximumBody: maximumBody, timeoutSeconds: timeoutSeconds)
            } catch Failure.connect {
                last = Failure.connect
            }
        }
        throw last
    }

    private static func exchange(
        _ method: String, _ endpoint: BlobEndpoint, address: BlobAddress, headers extra: [(String, String)], body: [UInt8]?,
        maximumBody: Int, timeoutSeconds: Int64
    ) async throws -> Response {
        guard let host = address.host, let port = NWEndpoint.Port(rawValue: UInt16(endpoint.port)) else { throw Failure.connect }
        let parameters: NWParameters
        if endpoint.usesTLS {
            let tls = NWProtocolTLS.Options()
            // The certificate is verified against the host name, not the
            // address dialled (the system trust store, default policy).
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, endpoint.host)
            parameters = NWParameters(tls: tls)
        } else {
            parameters = .tcp
        }
        parameters.preferNoProxies = true
        let connection = NWConnection(host: host, port: port, using: parameters)
        var request = "\(method) \(endpoint.path) HTTP/1.1\r\nHost: \(endpoint.host)\r\nConnection: close\r\nUser-Agent: Briglia-App\r\n"
        for (name, value) in extra { request += "\(name): \(value)\r\n" }
        request += "Content-Length: \(body?.count ?? 0)\r\n\r\n"
        var bytes = Array(request.utf8)
        if let body { bytes += body }
        let exchange = Exchange(connection: connection, request: bytes, maximumBody: maximumBody)
        return try await withThrowingTaskGroup(of: Response.self) { group in
            group.addTask { try await exchange.run() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(1, timeoutSeconds)) * 1_000_000_000)
                throw Failure.timeout
            }
            defer {
                group.cancelAll()
                connection.cancel()
            }
            guard let first = try await group.next() else { throw Failure.incomplete }
            return first
        }
    }

    /// One connection's request and answer.
    private final class Exchange: @unchecked Sendable {
        let connection: NWConnection
        let request: [UInt8]
        let maximumBody: Int
        private let queue = DispatchQueue(label: "briglia.blob.exchange")
        private var received: [UInt8] = []
        private var continuation: CheckedContinuation<Response, Error>?
        private var finished = false

        init(connection: NWConnection, request: [UInt8], maximumBody: Int) {
            self.connection = connection
            self.request = request
            self.maximumBody = maximumBody
        }

        func run() async throws -> Response {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    queue.async {
                        self.continuation = continuation
                        self.connection.stateUpdateHandler = { [weak self] state in self?.changed(state) }
                        self.connection.start(queue: self.queue)
                    }
                }
            } onCancel: {
                queue.async { self.finish(.failure(Failure.timeout)) }
            }
        }

        private func changed(_ state: NWConnection.State) {
            switch state {
            case .ready:
                connection.send(content: Data(request), completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    if error != nil { self.finish(.failure(Failure.connect)); return }
                    self.receive()
                })
            case .failed, .waiting:
                finish(.failure(Failure.connect))
            case .cancelled:
                finish(.failure(Failure.incomplete))
            default:
                break
            }
        }

        private func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
                guard let self else { return }
                if let data { self.received += data }
                if let response = self.parse(complete: complete || error != nil) {
                    self.finish(response)
                    return
                }
                if complete || error != nil {
                    self.finish(.failure(Failure.incomplete))
                    return
                }
                self.receive()
            }
        }

        /// The answer once it is complete, a failure once it cannot be, nil
        /// while more is needed.
        private func parse(complete: Bool) -> Result<Response, Error>? {
            // (Round 1, R8) what is kept of the answer is bounded: the head
            // (64 KiB, below), the body's cap, and framing of at most as much
            // again (a chunked answer of many tiny chunks is refused).
            if received.count > 65_536 + 2 * maximumBody + 4 * Self.maximumChunkLine { return .failure(Failure.tooLarge) }
            let separator: [UInt8] = [13, 10, 13, 10]
            guard let end = find(separator, in: received, from: 0) else {
                if received.count > 65_536 { return .failure(Failure.incomplete) }
                return complete ? .failure(Failure.incomplete) : nil
            }
            // (Round 2, note) a head of more than 64 KiB is refused, also when
            // its end has arrived.
            guard end <= 65_536 else { return .failure(Failure.incomplete) }
            guard let head = String(bytes: received[0..<end], encoding: .utf8) else { return .failure(Failure.incomplete) }
            var lines = head.components(separatedBy: "\r\n")
            let statusLine = lines.removeFirst().split(separator: " ", maxSplits: 2)
            guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/1."), let status = Int(statusLine[1]) else {
                return .failure(Failure.incomplete)
            }
            var headers: [(String, String)] = []
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers.append((String(line[..<colon]).trimmingCharacters(in: .whitespaces),
                                String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)))
            }
            func header(_ name: String) -> String? { headers.first { $0.0.lowercased() == name }?.1 }
            let bodyStart = end + 4
            let rest = Array(received[bodyStart...])
            if header("transfer-encoding")?.lowercased().contains("chunked") == true {
                return dechunk(rest, complete: complete).map { result in
                    result.map { Response(status: status, headers: headers, body: $0) }
                }
            }
            if let lengthText = header("content-length") {
                guard let length = Int(lengthText), length >= 0 else { return .failure(Failure.incomplete) }
                guard length <= maximumBody else { return .failure(Failure.tooLarge) }
                if rest.count >= length { return .success(Response(status: status, headers: headers, body: Array(rest.prefix(length)))) }
                return complete ? .failure(Failure.incomplete) : nil
            }
            if rest.count > maximumBody { return .failure(Failure.tooLarge) }
            return complete ? .success(Response(status: status, headers: headers, body: rest)) : nil
        }

        /// (Round 1, R8) a chunk's size line (with its extensions) is at
        /// most this long.
        static let maximumChunkLine = 1_024

        /// A chunked body (RFC 9112 §7.1), read strictly: a size line of at
        /// most `maximumChunkLine` bytes, hexadecimal digits only (an
        /// extension after `;` is ignored), a size checked against what is
        /// left of the cap before any arithmetic, and CRLF after every
        /// chunk. Anything else is a failure, never a trap.
        private func dechunk(_ bytes: [UInt8], complete: Bool) -> Result<[UInt8], Error>? {
            var out: [UInt8] = []
            var index = 0
            while true {
                guard let lineEnd = find([13, 10], in: bytes, from: index) else {
                    if bytes.count - index > Self.maximumChunkLine { return .failure(Failure.incomplete) }
                    return complete ? .failure(Failure.incomplete) : nil
                }
                guard lineEnd - index <= Self.maximumChunkLine,
                      let line = String(bytes: bytes[index..<lineEnd], encoding: .ascii) else { return .failure(Failure.incomplete) }
                let sizeText = (line.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
                guard !sizeText.isEmpty, sizeText.count <= 15, sizeText.allSatisfy(\.isHexDigit),
                      let size = Int(sizeText, radix: 16), size >= 0 else { return .failure(Failure.incomplete) }
                index = lineEnd + 2
                if size == 0 {
                    // (Round 2, note) the trailer section, each line bounded,
                    // up to its final empty line: without it the body is not
                    // complete.
                    while true {
                        guard let end = find([13, 10], in: bytes, from: index) else {
                            if bytes.count - index > Self.maximumChunkLine { return .failure(Failure.incomplete) }
                            return complete ? .failure(Failure.incomplete) : nil
                        }
                        guard end - index <= Self.maximumChunkLine else { return .failure(Failure.incomplete) }
                        if end == index { return .success(out) }
                        index = end + 2
                    }
                }
                guard size <= maximumBody - out.count else { return .failure(Failure.tooLarge) }
                guard bytes.count - index >= size + 2 else { return complete ? .failure(Failure.incomplete) : nil }
                out += bytes[index..<(index + size)]
                guard bytes[index + size] == 13, bytes[index + size + 1] == 10 else { return .failure(Failure.incomplete) }
                index += size + 2
            }
        }

        private func find(_ needle: [UInt8], in haystack: [UInt8], from start: Int) -> Int? {
            guard haystack.count >= needle.count, start <= haystack.count - needle.count else { return nil }
            for index in start...(haystack.count - needle.count) where Array(haystack[index..<(index + needle.count)]) == needle {
                return index
            }
            return nil
        }

        private func finish(_ result: Result<Response, Error>) {
            guard !finished, let continuation else { return }
            finished = true
            self.continuation = nil
            connection.cancel()
            continuation.resume(with: result)
        }
    }
}

/// The Blossom calls (plan §6.1): upload (`PUT /upload`), download
/// (`GET /<sha256>`) and delete (`DELETE /<sha256>`), each authorized by a
/// kind 24242 event signed with a key made for that one upload. Nothing here
/// keeps state; the caller records what was uploaded where, with which key.
struct BlossomClient: Sendable {
    /// 50 MB per file, plain bytes; the stored bytes carry the 16-byte tag.
    static let maximumFileBytes = 50 * 1_000_000
    static var maximumStoredBytes: Int { maximumFileBytes + BlobCipher.tagBytes }
    /// The relay fallback: stored bytes up to 256 KB travel inline.
    static let maximumInlineBytes = 256 * 1_024

    struct Timing: Sendable {
        var uploadSeconds: Int64 = 300
        var downloadSeconds: Int64 = 300
        var deleteSeconds: Int64 = 30
    }

    /// How a host address or a file URL becomes an endpoint. Production:
    /// `BlobEndpoint(url:)` (https only, no private address).
    let endpoint: @Sendable (String) -> BlobEndpoint?
    var timing = Timing()

    enum UploadFailure: Error, Equatable, Sendable {
        case address
        case refused(status: Int)
        case unreachable

        /// (Round 2, RR3) the host can no longer have stored it: the PUT never
        /// left (an address refused), or a 4xx answered it. A 5xx, a timeout or
        /// a lost connection leave its outcome not known.
        var isDefinite: Bool {
            switch self {
            case .address: return true
            case .refused(let status): return (400...499).contains(status)
            case .unreachable: return false
            }
        }
    }

    /// Uploads `stored` to the host at `base`. Success means a 2xx with a
    /// descriptor naming the same hash (and size, if given); the URL is built
    /// here (`<base>/<sha256>`), never taken from the host.
    func upload(_ stored: [UInt8], sha256Hex: String, to base: String, secret: LinkSecretKey, now: Int64) async -> Result<String, UploadFailure> {
        guard let host = endpoint(base) else { return .failure(.address) }
        var entropy = SystemEntropy()
        guard let authorization = try? BlossomAuth.header(.upload, sha256Hex: sha256Hex, now: now, secret: secret, entropy: &entropy) else {
            return .failure(.address)
        }
        let response: BlobHTTP.Response
        do {
            response = try await BlobHTTP.exchange(
                "PUT", host.with(path: "/upload"),
                headers: [("Authorization", authorization), ("Content-Type", "application/octet-stream"), ("X-SHA-256", sha256Hex)],
                body: stored, maximumBody: 16_384, timeoutSeconds: timing.uploadSeconds)
        } catch BlobHTTP.Failure.refused, BlobHTTP.Failure.forbiddenResolution {
            return .failure(.address)
        } catch {
            return .failure(.unreachable)
        }
        guard (200...299).contains(response.status) else { return .failure(.refused(status: response.status)) }
        guard let descriptor = try? JSONSerialization.jsonObject(with: Data(response.body)) as? [String: Any],
              let sha = descriptor["sha256"] as? String, LinkText.same(sha, sha256Hex) else {
            return .failure(.refused(status: response.status))
        }
        if let size = (descriptor["size"] as? NSNumber)?.intValue, size != stored.count { return .failure(.refused(status: response.status)) }
        return .success(host.base + "/" + sha256Hex)
    }

    enum Download: Equatable, Sendable {
        case bytes([UInt8])
        /// The host says the blob is not there (404, 410).
        case gone
        /// Not a URL the app will fetch.
        case refusedAddress
        /// Larger than the cap, by its header or by what arrived.
        case tooLarge
        /// Anything else: tried again later.
        case unavailable
    }

    func download(_ url: String, maximumBytes: Int) async -> Download {
        guard let target = endpoint(url) else { return .refusedAddress }
        do {
            let response = try await BlobHTTP.exchange("GET", target, maximumBody: maximumBytes, timeoutSeconds: timing.downloadSeconds)
            switch response.status {
            case 200: return .bytes(response.body)
            case 404, 410: return .gone
            default: return .unavailable
            }
        } catch BlobHTTP.Failure.tooLarge {
            return .tooLarge
        } catch BlobHTTP.Failure.refused, BlobHTTP.Failure.forbiddenResolution {
            return .refusedAddress
        } catch {
            return .unavailable
        }
    }

    /// (Round 2, RR3) what a DELETE came to: the host deleted the blob (2xx),
    /// says it is not there (404/410: it may still arrive, if its PUT's
    /// outcome was not known), or nothing is known (no answer, another status).
    enum DeleteResult: Equatable, Sendable { case deleted, notThere, failed }

    func delete(sha256Hex: String, at base: String, secret: LinkSecretKey, now: Int64) async -> DeleteResult {
        guard let host = endpoint(base) else { return .failed }
        var entropy = SystemEntropy()
        guard let authorization = try? BlossomAuth.header(.delete, sha256Hex: sha256Hex, now: now, secret: secret, entropy: &entropy),
              let response = try? await BlobHTTP.exchange(
                "DELETE", host.with(path: "/" + sha256Hex), headers: [("Authorization", authorization)],
                maximumBody: 16_384, timeoutSeconds: timing.deleteSeconds) else { return .failed }
        if (200...299).contains(response.status) { return .deleted }
        if response.status == 404 || response.status == 410 { return .notThere }
        return .failed
    }

    /// The default file hosts (the CLI's list at `2ad57185`, plan §1.3: the
    /// four that accepted encrypted uploads from a fresh key on 2026-11-13).
    static let defaultHosts = [
        "https://nostr.download",
        "https://blossom.yakihonne.com",
        "https://blossom.data.haus",
        "https://blossom.ditto.pub",
    ]

    /// Production: https only, no private address.
    static let production = BlossomClient(endpoint: { try? BlobEndpoint(url: $0) })
    /// Tests and the laboratory: the loopback seam only.
    static let loopback = BlossomClient(endpoint: { try? BlobEndpoint(loopback: $0) })
}
