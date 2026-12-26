import BrigliaLink
import Foundation
import Network
import PeerCore

// briglia-testpeer: the other end for the app's tests, on this Mac.
//
//   briglia-testpeer [--port N] [--name NAME] [--echo]
//
// It runs two things in one process, on the loopback interface only:
//   - a fake Nostr relay (BrigliaLink's in-memory `FakeRelay`) behind a
//     WebSocket server on ws://127.0.0.1:<port>;
//   - the assistant's end of the phone link (BrigliaLink's `AssistantLink`)
//     as one more client of that relay.
//
// One command per line on standard input, one JSON object per event on
// standard output:
//
//   offer                 opens a pairing; prints the text of the QR code
//   say <text>            the assistant writes to every paired phone
//   echo on|off           answer every text with "Echo: <text>"
//   fail-next <n>         do not save the next n texts (the phone resends)
//   relay lose <n>        the relay accepts the next n events and loses them
//   relay duplicate on|off   the relay delivers every event twice
//   relay drop            the relay closes every connection
//   relay replay          the relay serves again everything it ever stored
//   computer off|on       the assistant stops / starts reading the relay
//   remove [erase]        removes the phone that was paired last, on the
//                         computer: plainly, or "remove and erase"
//   wipe                  the assistant's "delete my data"
//   status                counts
//   quit
//
// TEST ONLY. No model, no account, nothing but 127.0.0.1, synthetic keys.

setvbuf(stdout, nil, _IOLBF, 0)

func line(_ event: String, _ members: [(String, LinkJSON)] = []) {
    print(LinkJSON.object([LinkJSON.Member("event", .string(event))] + members.map { LinkJSON.Member($0.0, $0.1) }).encoded())
}

func now() -> LinkTime {
    LinkTime(milliseconds: Int64((Date().timeIntervalSince1970 * 1000).rounded()))
}

var port: UInt16 = 0
var name = "Bree"
var echo = false
var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
    let argument = arguments.removeFirst()
    switch argument {
    case "--port": port = arguments.isEmpty ? 0 : UInt16(arguments.removeFirst()) ?? 0
    case "--name": if !arguments.isEmpty { name = arguments.removeFirst() }
    case "--echo": echo = true
    default:
        FileHandle.standardError.write(Data("unknown argument \(argument)\n".utf8))
        exit(2)
    }
}

let queue = DispatchQueue(label: "briglia-testpeer")
let socketOptions = NWProtocolWebSocket.Options()
socketOptions.autoReplyPing = true
socketOptions.maximumMessageSize = 65_536
let parameters = NWParameters.tcp
parameters.defaultProtocolStack.applicationProtocols.insert(socketOptions, at: 0)
parameters.allowLocalEndpointReuse = true
// The loopback interface, and nothing else.
parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)

let listener: NWListener
do {
    listener = try NWListener(using: parameters)
} catch {
    FileHandle.standardError.write(Data("cannot listen on 127.0.0.1:\(port): \(error)\n".utf8))
    exit(1)
}

// Everything below runs on `queue`.
var room: RelayRoom?
var assistant: PeerAssistant?
var connections: [Int: NWConnection] = [:]

func send(_ frame: String, on connection: NWConnection) {
    let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
    let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
    connection.send(content: Data(frame.utf8), contentContext: context, isComplete: true, completion: .idempotent)
}

func listen(_ connection: NWConnection, client: Int) {
    connection.receiveMessage { content, context, _, error in
        guard error == nil, let context, let room, let assistant,
              let metadata = context.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata else {
            connection.cancel()
            return
        }
        switch metadata.opcode {
        case .text:
            room.receive(Array(content ?? Data()), from: client, now: now())
            assistant.drainFrames(now: now())
        case .close:
            connection.cancel()
            return
        default:
            break
        }
        listen(connection, client: client)
    }
}

listener.newConnectionHandler = { connection in
    var client: Int?
    connection.stateUpdateHandler = { state in
        switch state {
        case .ready:
            guard let room, client == nil else { return }
            let attached = room.attach { frame in send(frame, on: connection) }
            client = attached
            connections[attached] = connection
            line("relay-client", [("client", .integer(Int64(attached))), ("open", .integer(Int64(connections.count)))])
            listen(connection, client: attached)
        case .failed, .cancelled:
            if let attached = client {
                room?.detach(attached)
                connections[attached] = nil
                client = nil
                line("relay-client-gone", [("client", .integer(Int64(attached))), ("open", .integer(Int64(connections.count)))])
            }
        default:
            break
        }
    }
    connection.start(queue: queue)
}

listener.stateUpdateHandler = { state in
    switch state {
    case .ready:
        guard room == nil, let bound = listener.port else { return }
        let address = "ws://127.0.0.1:\(bound.rawValue)"
        let made = RelayRoom(address: address)
        let peer = PeerAssistant(name: name, relayAddress: address, room: made)
        peer.echo = echo
        peer.onEvent = { event, details in line(event, details.map { ($0.0, .string($0.1)) }) }
        room = made
        assistant = peer
        peer.start(now: now())
        line("listening", [("address", .string(address)), ("assistant", .string(peer.publicKey.hex))])
    case .failed(let error):
        FileHandle.standardError.write(Data("the listener failed: \(error)\n".utf8))
        exit(1)
    default:
        break
    }
}
listener.start(queue: queue)

let timer = DispatchSource.makeTimerSource(queue: queue)
timer.schedule(deadline: .now() + 1, repeating: 1)
timer.setEventHandler { assistant?.tick(now: now()) }
timer.resume()

func command(_ text: String) {
    guard let room, let assistant else {
        line("error", [("what", .string("not ready"))])
        return
    }
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    let word = trimmed.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
    let rest = String(trimmed.dropFirst(word.count)).trimmingCharacters(in: .whitespaces)
    do {
        switch word {
        case "":
            break
        case "offer":
            line("offer", [("code", .string(try assistant.offer(now: now())))])
        case "say":
            try assistant.post(rest, now: now())
            line("said", [("text", .string(rest))])
        case "echo":
            assistant.echo = rest == "on"
        case "fail-next":
            assistant.failNextCarriers = Int(rest) ?? 0
        case "relay":
            let parts = rest.split(separator: " ").map(String.init)
            switch parts.first ?? "" {
            case "lose": room.relay.faults.loseNext = Int(parts.dropFirst().first ?? "") ?? 0
            case "duplicate": room.relay.faults.duplicate = parts.dropFirst().first == "on"
            case "drop":
                for connection in connections.values { connection.cancel() }
            case "replay":
                room.replayEverything()
                assistant.drainFrames(now: now())
            default: line("error", [("what", .string("unknown relay command"))])
            }
        case "computer":
            if rest == "off" { assistant.stop() } else if !assistant.isRunning { assistant.start(now: now()) }
            line("computer", [("on", .string(assistant.isRunning ? "yes" : "no"))])
        case "remove":
            guard let device = assistant.devices.last else {
                line("error", [("what", .string("no phone is paired"))])
                break
            }
            try assistant.unpair(device.key, erase: rest == "erase", now: now())
            line("removed", [("device", .string(device.key.hex)), ("erase", .string(rest == "erase" ? "yes" : "no"))])
        case "wipe":
            try assistant.wipe(now: now())
            line("wiped")
        case "status":
            line("status", [
                ("devices", .integer(Int64(assistant.devices.count))), ("texts", .integer(Int64(assistant.texts.count))),
                ("stored", .integer(Int64(room.relay.storedCount))), ("open", .integer(Int64(connections.count))),
                ("acknowledged", .integer(assistant.devices.first?.acknowledged ?? 0)),
                ("counter", .integer(assistant.devices.first?.counter ?? 0)),
            ])
        case "quit":
            line("bye")
            exit(0)
        default:
            line("error", [("what", .string("unknown command"))])
        }
    } catch {
        line("error", [("what", .string("\(error)"))])
    }
}

let reader = Thread {
    while let text = readLine(strippingNewline: true) {
        queue.async { command(text) }
    }
    // Standard input ended: so does the peer.
    queue.async { exit(0) }
}
reader.start()
dispatchMain()
