import BrigliaLink
import Foundation
import XCTest

final class AdditionalLinkCacheTests: XCTestCase {
    @MainActor
    func testOneHostPerSlotThroughReuseStopAndReopen() async throws {
        let slot = LinkSlot.additional(try AIChoiceLink(extra: true).key)
        let cache = AdditionalLinkCache<NSObject>()
        var creations = 0
        @MainActor func open() throws -> NSObject {
            try cache.open(slot) {
                creations += 1
                return NSObject()
            }
        }

        XCTAssertThrowsError(try cache.open(.legacy) { NSObject() })
        let original = try open()
        XCTAssertTrue(try open() === original)
        let failed = await cache.close(original, in: slot) {
            XCTAssertFalse(cache.isOpen(original, in: slot))
            XCTAssertNil(try? open())
            return false
        }
        XCTAssertFalse(failed)
        XCTAssertTrue(try open() === original)
        XCTAssertEqual(creations, 1)
        let stopped = await cache.close(original, in: slot) { true }
        XCTAssertTrue(stopped)
        let next = try open()
        XCTAssertFalse(next === original)
        let stale = await cache.close(original, in: slot) {
            XCTFail("A former owner cannot stop its replacement")
            return true
        }
        XCTAssertFalse(stale)
        XCTAssertTrue(try open() === next)
        XCTAssertEqual(creations, 2)
    }
}

/// Inspect the actual publications at the phone's socket boundary. All
/// addresses, stores, clock readings and replies are local to the test.
final class PhonePresenceHandoffTests: XCTestCase {
    private let phone = try! LinkSecretKey(bytes: Array(repeating: 0, count: 31) + [1])
    private let peer = try! LinkSecretKey(bytes: Array(repeating: 0, count: 31) + [2])
    private let challenge = String(repeating: "a", count: 32)
    private let clock = ManualClock()
    private var now: LinkTime { clock.now() }

    private func publications(_ frames: [String]) throws -> [NostrEvent] {
        try frames.compactMap { frame in
            switch try ClientFrame(frame: Array(frame.utf8)) {
            case .request: return nil
            case .publish(let event): return event
            default: throw TestFailure.injected
            }
        }
    }

    private func controls(_ events: [NostrEvent], from device: LinkPublicKey) throws -> [ControlMessage] {
        try events.map { event in
            let opened = try GiftWrap.unwrap(event, recipient: peer, now: now.seconds, acceptSigner: { $0 == device })
            let envelope = try LinkEnvelope(rumor: opened.rumor, recipient: peer.publicKey)
            guard case .control(let message) = envelope.body else { throw TestFailure.injected }
            return message
        }
    }

    /// Only the host pump writes. Each expectation lets the test supply the
    /// next input after an actual send, independent of task scheduling.
    private final class Socket: RelaySocketFactory, RelaySocket, @unchecked Sendable {
        private let lock = NSLock()
        private var deliver: (@Sendable (SocketEvent) -> Bool)?
        private var sent: [String] = []
        let pair = XCTestExpectation(description: "pair request")
        let hello = XCTestExpectation(description: "phone hello")
        let initial = XCTestExpectation(description: "sync, presence and state request")
        let prompted = XCTestExpectation(description: "prompted hello")
        let repeated = XCTestExpectation(description: "new sync and current presence")

        var frames: [String] { lock.withLock { sent } }

        func open(_ address: RelayAddress, deliver: @escaping @Sendable (SocketEvent) -> Bool) -> RelaySocket {
            lock.withLock { self.deliver = deliver }
            _ = deliver(.opened)
            return self
        }

        func receive(_ event: NostrEvent) {
            let frame = RelayFrame.event(subscription: RelayHub.subscription, event: event)
            let sink = lock.withLock { deliver }
            _ = sink?(.text(Array(frame.encoded().utf8)))
        }

        func send(_ frame: String) {
            let count = lock.withLock {
                sent.append(frame)
                return sent.count
            }
            // The first frame is the subscription.
            switch count {
            case 2: pair.fulfill()
            case 3: hello.fulfill()
            case 6: initial.fulfill()
            case 8: prompted.fulfill()
            case 10: repeated.fulfill()
            default: break
            }
        }

        func ping() {}
        func resume() {}
        func close() { lock.withLock { deliver = nil } }
    }

    func testHostSendsCurrentPresenceOnceAfterEachMatchingSyncWithoutReplies() async throws {
        let socket = Socket()
        let keys = MemoryKeyStore()
        let memory = try XCTUnwrap(URL(string: "%3Amemory%3A"))
        guard memory.path == ":memory:" else { return XCTFail("Memory database required") }
        var config = PhoneHost.Configuration()
        config.runsTicker = false
        let host = PhoneHost(keys: keys, storage: MemoryLinkStorage(disk: MemoryDisk()),
                             chat: SQLiteChatStore(url: memory, clock: clock, preparing: true),
                             factory: socket, clock: clock, configuration: config) { _ in }
        let offer = try PairingOffer(assistant: peer.publicKey, relays: ["wss://relay.example.com"],
                                     secret: Array(repeating: 3, count: 16), name: "Test", expiresAt: now.seconds + 60)
        await host.start()
        await host.inFront()
        do {
            _ = try await host.pair(payload: offer.payload())
            await fulfillment(of: [socket.pair], timeout: 5)
            let device = try XCTUnwrap(keys.current?.publicKey)
            func reply(_ message: ControlMessage) throws {
                var entropy = SystemEntropy()
                let rumor = try LinkEnvelope(body: .control(message), sentAt: now).rumor(from: peer.publicKey, to: device)
                socket.receive(try GiftWrap.wrap(rumor, author: peer, recipient: device, delivery: .durable,
                                                 now: now.seconds, entropy: &entropy))
            }
            func answerHello(_ nonce: String) throws {
                let messages = try controls(publications(socket.frames), from: device)
                XCTAssertEqual(messages.last?.type, .hello)
                let echo = try XCTUnwrap(messages.last?.text("n"))
                try reply(ControlMessage(.hello, [
                    .init("echo", .string(echo)), .init("n", .string(nonce)), .init("pairing", .integer(1)),
                    .init("wipe", .integer(0)), .init("floor", .integer(0)), .init("cutoff", .integer(0)),
                    .init("high", .integer(0)), .init("accepted", .integer(0))
                ]))
            }
            try reply(ControlMessage(.pairOK, [.init("pairing", .integer(1)), .init("wipe", .integer(0))]))
            await fulfillment(of: [socket.hello], timeout: 5)
            let opening = await host.snapshot()
            XCTAssertNil(opening.presenceSaid)
            XCTAssertEqual(try controls(publications(socket.frames), from: device).map(\.type), [.pairRequest, .hello])
            try answerHello(challenge)
            await fulfillment(of: [socket.initial], timeout: 5)
            await host.inFront()
            await host.background()
            await host.background()
            let first = await host.snapshot()
            XCTAssertEqual(first.presenceSaid, "background")
            XCTAssertEqual(first.counted["presenceSaid"], 2)

            // PhoneLink itself opens this session. The host's begin()
            // counter does not distinguish it from the previous one.
            try reply(ControlMessage(.hello, [.init("n", .string(String(repeating: "b", count: 32)))]))
            await fulfillment(of: [socket.prompted], timeout: 5)
            let next = String(repeating: "c", count: 32)
            try answerHello(next)
            await fulfillment(of: [socket.repeated], timeout: 5)
            await host.background()
            let second = await host.snapshot()
            XCTAssertEqual(second.sessions, first.sessions)
            XCTAssertEqual(second.counted["presenceSaid"], 3)
            let events = try publications(socket.frames)
            let messages = try controls(events, from: device)
            XCTAssertEqual(messages.map(\.type), [.pairRequest, .hello, .reconcile, .presence, .stateGet,
                                                  .presence, .hello, .reconcile, .presence])
            XCTAssertEqual(messages.compactMap { $0.text("echo") }, [challenge, next])
            XCTAssertEqual(messages.compactMap { $0.text("state") }, ["active", "background", "background"])
            XCTAssertEqual(events.map(\.kind), messages.map { $0.type == .presence ? GiftWrap.ephemeralKind : GiftWrap.durableKind })
        } catch {
            await host.stop()
            throw error
        }
        await host.stop()
    }

    private func setupHub(_ count: Int = 1) throws -> (RelayHub, ScriptedFactory) {
        let factory = ScriptedFactory()
        let addresses = try (0..<count).map { try XCTUnwrap(RelayAddress("wss://relay\($0).example.com")) }
        let hub = RelayHub(addresses: addresses, identity: phone, factory: factory, jitter: { 1 }) { _, _, _ in true }
        hub.start(now: now)
        _ = hub.socketEvent(line: 0, serial: 1, .opened, now: now)
        return (hub, factory)
    }

    private func outgoing(_ control: ControlMessage, delivery: GiftWrap.Delivery = .durable) throws -> Transmission {
        let rumor = try LinkEnvelope(body: .control(control), sentAt: now).rumor(from: phone.publicKey, to: peer.publicKey)
        return Transmission(recipient: peer.publicKey, rumor: rumor, delivery: delivery)
    }

    private func sync(_ echo: String, wipe: Int64 = 0) throws -> Transmission {
        try outgoing(ControlMessage(.reconcile, [
            .init("echo", .string(echo)), .init("have", .integer(0)), .init("wipe", .integer(wipe))
        ]))
    }

    private func say(_ state: String, on hub: RelayHub) throws -> Bool {
        guard hub.preparePresence(state, now: now) else { return false }
        let notice = try outgoing(ControlMessage(.presence, [.init("state", .string(state))]), delivery: .ephemeral)
        hub.transmit(notice, now: now)
        return hub.presenceSaid == state
    }

    func testNonFirstSyncDoesNotBlockAckOrWaitForLaterTickets() throws {
        let (hub, factory) = try setupHub()
        defer { hub.shut() }
        let socket = try XCTUnwrap(factory.sockets.first)
        hub.beginPresenceSession(recipient: peer.publicKey, challenge: challenge, wipe: 0)
        hub.transmit(try sync(challenge, wipe: 1), now: now)
        hub.transmit(try sync(challenge), now: now)
        hub.transmit(try outgoing(ControlMessage(.stateGet, [
            .init("id", .string("later")), .init("sections", .array([.string("status")]))
        ])), now: now)
        XCTAssertFalse(try say("active", on: hub))
        hub.transmit(try outgoing(ControlMessage(.ack, [.init("upto", .integer(1))]), delivery: .ephemeral), now: now)
        XCTAssertEqual(try publications(socket.sent).map(\.kind), [GiftWrap.ephemeralKind])
        hub.turn(now: now)
        XCTAssertFalse(try say("active", on: hub))
        XCTAssertEqual(hub.inFlight, 1)
        hub.turn(now: now)
        XCTAssertTrue(hub.wantsTurn)
        XCTAssertTrue(try say("background", on: hub))
        XCTAssertFalse(try say("background", on: hub))
        hub.turn(now: now)
        let messages = try controls(publications(socket.sent), from: phone.publicKey)
        XCTAssertEqual(messages.map(\.type), [.ack, .reconcile, .reconcile, .presence, .stateGet])
        XCTAssertEqual(messages.compactMap { $0.number("wipe") }, [1, 0])
        XCTAssertEqual(messages.compactMap { $0.text("state") }, ["background"])
    }

    func testWithdrawnFailedAndSupersededTicketsCannotReleasePresence() throws {
        let (hub, factory) = try setupHub()
        defer { hub.shut() }
        let socket = try XCTUnwrap(factory.sockets.first)
        let original = try sync(challenge)
        XCTAssertFalse(try say("active", on: hub))
        hub.beginPresenceSession(recipient: peer.publicKey, challenge: challenge, wipe: 0)
        hub.transmit(original, now: now)
        hub.withdraw { $0.rumor.id == original.rumor.id }
        hub.turn(now: now)
        XCTAssertFalse(try say("active", on: hub))
        // A rumor the hub cannot wrap with its identity.
        let foreign = try NostrRumor(kind: original.rumor.kind, tags: original.rumor.tags,
                                     content: original.rumor.content, createdAt: now.seconds, author: peer.publicKey)
        hub.transmit(Transmission(recipient: peer.publicKey, rumor: foreign, delivery: .durable), now: now)
        hub.turn(now: now)
        XCTAssertEqual(hub.waiting, 0)
        XCTAssertTrue(try publications(socket.sent).isEmpty)
        XCTAssertFalse(try say("background", on: hub))

        hub.transmit(original, now: now)
        hub.beginPresenceSession(recipient: peer.publicKey, challenge: challenge, wipe: 0)
        hub.turn(now: now)
        XCTAssertFalse(try say("active", on: hub))
        clock.advance(seconds: 1)
        hub.transmit(try sync(String(repeating: "d", count: 32)), now: now)
        hub.turn(now: now)
        XCTAssertFalse(try say("active", on: hub))
        hub.transmit(try sync(challenge), now: now)
        hub.turn(now: now)
        XCTAssertTrue(try say("active", on: hub))
        hub.cancel(recipient: peer.publicKey)
        XCTAssertNil(hub.presenceSaid)
        XCTAssertFalse(try say("background", on: hub))
        XCTAssertEqual(try controls(publications(socket.sent), from: phone.publicKey).map(\.type),
                       [.reconcile, .reconcile, .reconcile, .presence])
    }

    func testFullSocketNeedsActualSyncRetryAndRoomForCurrentPresence() throws {
        let (hub, factory) = try setupHub()
        defer { hub.shut() }
        let socket = try XCTUnwrap(factory.sockets.first)
        hub.beginPresenceSession(recipient: peer.publicKey, challenge: challenge, wipe: 0)
        let ack = try outgoing(ControlMessage(.ack, [.init("upto", .integer(1))]), delivery: .ephemeral)
        for _ in 0..<RelaySession.maximumAwaiting { hub.transmit(ack, now: now) }
        let full = socket.sent.count
        let first = try publications(Array(socket.sent.prefix(3)))
        XCTAssertEqual(first.count, 2)
        func free(_ event: NostrEvent) {
            let ok = RelayFrame.ok(eventID: event.id, accepted: true, message: "")
            _ = hub.socketEvent(line: 0, serial: 1, .text(Array(ok.encoded().utf8)), now: now)
        }

        hub.transmit(try sync(challenge), now: now)
        hub.turn(now: now)
        XCTAssertEqual(socket.sent.count, full)
        XCTAssertEqual(hub.inFlight, 0)
        free(try XCTUnwrap(first.first))
        XCTAssertFalse(try say("active", on: hub), "A failed handoff must not qualify the socket")
        clock.advance(seconds: 5)
        _ = hub.tick(now: now)
        hub.turn(now: now)
        XCTAssertEqual(hub.inFlight, 1)
        XCTAssertFalse(try say("active", on: hub))
        XCTAssertNil(hub.presenceSaid)
        free(try XCTUnwrap(first.last))
        XCTAssertTrue(try say("background", on: hub))
        XCTAssertFalse(try say("background", on: hub))
        let messages = try controls(publications(Array(socket.sent.dropFirst(full))), from: phone.publicKey)
        XCTAssertEqual(messages.map(\.type), [.reconcile, .presence])
        XCTAssertEqual(messages.last?.text("state"), "background")
    }

    func testAuthenticationRetriesDurableButNotSupersededPresence() throws {
        let (hub, factory) = try setupHub()
        defer { hub.shut() }
        let socket = try XCTUnwrap(factory.sockets.first)
        func receive(_ frame: RelayFrame) {
            _ = hub.socketEvent(line: 0, serial: 1, .text(Array(frame.encoded().utf8)), now: now)
        }
        hub.beginPresenceSession(recipient: peer.publicKey, challenge: challenge, wipe: 0)
        hub.transmit(try sync(challenge), now: now)
        hub.turn(now: now)
        XCTAssertTrue(try say("active", on: hub))
        let initial = try publications(socket.sent)
        let durable = try XCTUnwrap(initial.first)
        for event in initial { receive(.ok(eventID: event.id, accepted: false, message: "auth-required:")) }
        XCTAssertTrue(try say("background", on: hub))
        let background = try XCTUnwrap(publications(socket.sent).last)
        receive(.ok(eventID: background.id, accepted: false, message: "auth-required:"))
        hub.endPresenceSession()
        receive(.challenge("authenticate"))
        let frame = try XCTUnwrap(socket.sent.last)
        guard case .authenticate(let auth) = try ClientFrame(frame: Array(frame.utf8)) else { return XCTFail() }
        let before = socket.sent.count
        receive(.ok(eventID: auth.id, accepted: true, message: ""))
        XCTAssertEqual(try publications(Array(socket.sent.dropFirst(before))), [durable])
        XCTAssertFalse(try say("active", on: hub))
    }

    func testLateRelayAndReconnectNeedTheirOwnHandoff() throws {
        let (hub, factory) = try setupHub(2)
        defer { hub.shut() }
        let first = try XCTUnwrap(factory.sockets.first)
        let late = try XCTUnwrap(factory.sockets.last)
        hub.beginPresenceSession(recipient: peer.publicKey, challenge: challenge, wipe: 0)
        hub.transmit(try sync(challenge), now: now)
        hub.turn(now: now)
        let id = try XCTUnwrap(publications(first.sent).first?.id)
        let ok = RelayFrame.ok(eventID: id, accepted: true, message: "")
        _ = hub.socketEvent(line: 0, serial: 1, .text(Array(ok.encoded().utf8)), now: now)
        _ = hub.socketEvent(line: 1, serial: 1, .opened, now: now)
        XCTAssertTrue(try say("active", on: hub))
        XCTAssertTrue(try publications(late.sent).isEmpty)
        _ = hub.socketEvent(line: 0, serial: 1, .closed, now: now)
        XCTAssertFalse(try say("background", on: hub))
        XCTAssertTrue(try publications(late.sent).isEmpty)
        hub.turn(now: now)
        XCTAssertTrue(try say("background", on: hub))
        XCTAssertEqual(try controls(publications(first.sent), from: phone.publicKey).map(\.type), [.reconcile, .presence])
        XCTAssertEqual(try controls(publications(late.sent), from: phone.publicKey).map(\.type), [.reconcile, .presence])
        _ = hub.rest(now: now)
        hub.wake(now: now)
        _ = hub.socketEvent(line: 0, serial: 2, .opened, now: now)
        _ = hub.socketEvent(line: 0, serial: 1, .opened, now: now)
        hub.turn(now: now)
        XCTAssertFalse(try say("active", on: hub))
        let next = String(repeating: "e", count: 32)
        hub.beginPresenceSession(recipient: peer.publicKey, challenge: next, wipe: 0)
        hub.transmit(try sync(next), now: now)
        XCTAssertFalse(try say("active", on: hub))
        hub.turn(now: now)
        XCTAssertTrue(try say("active", on: hub))
        let current = try XCTUnwrap(factory.sockets.dropFirst(2).first)
        let sent = try controls(publications(current.sent), from: phone.publicKey)
        XCTAssertEqual(sent.suffix(2).map(\.type), [.reconcile, .presence])
        XCTAssertEqual(sent.compactMap { $0.text("echo") }.last, next)
        XCTAssertEqual(sent.compactMap { $0.text("state") }, ["active"])
    }
}
