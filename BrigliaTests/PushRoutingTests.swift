import BrigliaLink
import XCTest

/// Manual time, local files and the in-memory relay only.
final class PushRoutingTests: XCTestCase {
    private var world: TestWorld!
    private var phone: TestPhone!
    private var host: PhoneHost!
    private var folder: URL!
    private let address = PushToken(token: "00ff", capability: "synthetic", environment: "sandbox")

    override func setUp() async throws {
        world = TestWorld(clock: ManualClock())
        phone = TestPhone(world: world)
        folder = phone.directory.appendingPathComponent("Push", isDirectory: true)
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        phone = nil
        world = nil
    }

    private func start() async {
        var config = PhoneHost.Configuration()
        config.runsTicker = false
        config.pushRoutes = PushRoutes(directory: folder)
        host = PhoneHost(keys: phone.keys, storage: MemoryLinkStorage(disk: phone.disk), chat: phone.chat,
                         factory: world.factory, clock: world.clock, configuration: config) { [recorder = phone.recorder] in
            recorder.take($0)
        }
        await host.start()
    }

    private func pair() async throws {
        await start()
        try await host.pair(payload: world.offer())
        await until("authenticated session") {
            self.phone.recorder.snapshot.reconciled && self.phone.recorder.snapshot.chatLoaded
        }
    }

    /// The computer takes a route with the push address.
    private func support() {
        world.act { _, peer, _ in
            peer.stateSections["assistants"] = .object([.init(AssistantDiscovery.pushRoute, .bool(true))])
        }
    }

    private var assistant: String { world.act { _, peer, _ in peer.publicKey.hex } }

    private var registrations: [ControlMessage] {
        world.act { _, peer, _ in peer.requests.filter { $0.type == .pushRegister } }
    }

    private var inquiries: [ControlMessage] {
        world.act { _, peer, _ in peer.requests.filter(AssistantDiscovery.wantsPushRoute) }
    }

    private func settled(_ count: Int) async {
        await until("numbered registration settled") {
            self.registrations.count == count && self.phone.recorder.snapshot.push == "registered"
        }
    }

    private func tick(_ seconds: Double) async {
        world.clock.advance(seconds: seconds)
        await host.tick()
        world.tickAssistants()
    }

    /// The registration of build 7: address and capability, nothing else.
    private func assertAsToday(_ message: ControlMessage, file: StaticString = #filePath, line: UInt = #line) throws {
        let today = try ControlMessage(.pushRegister, [
            .init("id", .string(try XCTUnwrap(message.requestID))), .init("token", .string(address.token)),
            .init("capability", .string(address.capability)), .init("environment", .string(address.environment))
        ])
        XCTAssertTrue(message == today, file: file, line: line)
    }

    func testComputerThatTakesRoutesGetsOneRegistrationWithTheRouteOfItsAssistant() async throws {
        try await pair()
        support()
        await host.setPushToken(address)
        await settled(1)
        let message = try XCTUnwrap(registrations.first)
        let route = try XCTUnwrap(message.text("notification_route").flatMap(PushRoute.init))
        XCTAssertEqual(try PushRoutes(directory: folder).assistant(for: route), assistant)
        XCTAssertFalse(String(reflecting: phone.recorder.snapshot).contains(route.hex))
        XCTAssertFalse(phone.recorder.problems.contains { $0.contains(route.hex) })
        for _ in 0..<3 { await tick(5) }
        XCTAssertEqual(registrations.count, 1)
        XCTAssertEqual(inquiries.count, 1)

        // The app starts again: the same route.
        await host.stop()
        await start()
        await host.setPushToken(address)
        await settled(2)
        XCTAssertEqual(registrations.last?.text("notification_route"), route.hex)
    }

    func testOlderComputerGetsTheRegistrationOfToday() async throws {
        try await pair()
        await host.setPushToken(address)
        await settled(1)
        for _ in 0..<4 { await tick(5) }
        XCTAssertEqual(registrations.count, 1)
        try assertAsToday(XCTUnwrap(registrations.first))
        XCTAssertEqual(inquiries.count, 1)
    }

    func testComputerThatDoesNotAnswerGetsTheRegistrationOfTodayAndLaterTheRoute() async throws {
        try await pair()
        support()
        world.act { _, peer, _ in peer.answerRequests = false }
        await host.setPushToken(address)
        await until("the question") { self.inquiries.count == 1 }
        await tick(5)
        XCTAssertTrue(registrations.isEmpty)
        await tick(5)
        await until("the registration without an answer") { self.registrations.count == 1 }
        try assertAsToday(XCTUnwrap(registrations.first))
        world.act { _, peer, now in
            peer.answerRequests = true
            peer.answerHeldRequests(now: now)
        }
        await tick(1)
        await settled(2)
        XCTAssertNotNil(registrations.last?.text("notification_route"))
    }

    func testRoutesThatCannotBeReadLeaveTheRegistrationOfTodayUntilTheyCan() async throws {
        // A folder in the place of the file: there, and not readable.
        let file = folder.appendingPathComponent("routes.json")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        try await pair()
        support()
        await host.setPushToken(address)
        await settled(1)
        await tick(5)
        XCTAssertEqual(registrations.count, 1)
        try assertAsToday(XCTUnwrap(registrations.first))
        try FileManager.default.removeItem(at: file)
        await tick(5)
        await settled(2)
        XCTAssertNotNil(registrations.last?.text("notification_route"))
    }

    /// The wipe takes what still waited on the phone with it, also the
    /// registration: made again, without a restart of the app.
    func testRegistrationThatWaitedWhenTheComputerWipedItsDataIsMadeAgain() async throws {
        try await pair()
        let before = try XCTUnwrap(phone.recorder.snapshot.scope)
        // The registration does not get through to the computer. (One that
        // does is answered at once, before the computer does anything else.)
        world.act { _, peer, _ in peer.deaf = true }
        await host.setPushToken(address)
        await until("the registration") {
            await self.tick(1)
            return self.phone.recorder.snapshot.push == "asked" && self.world.act { _, peer, _ in
                peer.heardWhileDeaf.contains(ControlType.pushRegister.rawValue)
            }
        }
        try world.act { _, peer, now in
            try peer.wipe(now: now)
            peer.deaf = false
        }
        await until("the wipe was applied, and the registration made again") {
            await self.tick(1)
            let snapshot = self.phone.recorder.snapshot
            return snapshot.scope != nil && snapshot.scope != before && snapshot.push == "registered"
        }
        // The computer took one alone, the one made after the wipe.
        XCTAssertEqual(registrations.count, 1)
        for _ in 0..<3 { await tick(5) }
        XCTAssertEqual(registrations.count, 1)
    }

    func testEachAssistantHasItsOwnRouteThatStays() throws {
        let routes = PushRoutes(directory: folder)
        let first = try XCTUnwrap(routes.route(for: "one"))
        let second = try XCTUnwrap(routes.route(for: "two"))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(routes.route(for: "one"), first)
        let later = PushRoutes(directory: folder)
        XCTAssertEqual(later.route(for: "two"), second)
        XCTAssertEqual(try later.assistant(for: first), "one")
        XCTAssertNil(try later.assistant(for: XCTUnwrap(PushRoute(String(repeating: "0", count: 32)))))
        for text in ["", "one", String(repeating: "A", count: 32), String(repeating: "a", count: 31), first.hex + "0"] {
            XCTAssertNil(PushRoute(text))
        }

        // A damaged file is made again.
        try DurableFile.write(Array("damaged".utf8), to: folder.appendingPathComponent("routes.json"))
        let again = PushRoutes(directory: folder)
        XCTAssertNil(try again.assistant(for: first))
        XCTAssertNotEqual(again.route(for: "one"), first)
    }

    func testPositiveReplyCannotBypassDurableFailureRecoveryOrPermanentRefusal() throws {
        let route = try XCTUnwrap(PushRoute(String(repeating: "a1", count: 16)))
        var registration = PushRegistration()
        registration.follow(pairing: "one", token: address)
        registration.unsure("generic")
        registration.upgrade(to: route)
        XCTAssertFalse(registration.due(now: 0))
        registration.settleUnsure(waiting: ["generic"], now: 0)
        registration.upgrade(to: route)
        XCTAssertEqual(registration.waitingID, "generic")
        XCTAssertFalse(registration.took(outcome: "old", state: "result", ok: true, code: nil, now: 0))
        XCTAssertTrue(registration.took(outcome: "generic", state: "result", ok: false, code: "storage", now: 0))
        registration.upgrade(to: route)
        XCTAssertFalse(registration.due(now: 59_999))
        XCTAssertTrue(registration.due(now: 60_000))
        registration.submitting(route)
        registration.asked("updated")
        XCTAssertTrue(registration.took(outcome: "updated", state: "result", ok: true, code: nil, now: 60_001))
        registration.upgrade(to: route)
        XCTAssertFalse(registration.due(now: 180_000))
        registration.follow(pairing: "another", token: address)
        registration.asked("legacy")
        XCTAssertTrue(registration.took(outcome: "legacy", state: "refused", ok: false, code: "unsupported", now: 0))
        registration.upgrade(to: route)
        XCTAssertFalse(registration.due(now: 600_000))
    }

    func testIndependentProbeExpiryReorderingAndBoundedSilence() throws {
        var discovery = PushRouteDiscovery()
        XCTAssertTrue(discovery.awaited)
        let first = try XCTUnwrap(discovery.next(now: 0))
        XCTAssertTrue(discovery.awaited)
        let second = try XCTUnwrap(discovery.next(now: 10_000))
        XCTAssertFalse(discovery.awaited)
        XCTAssertNotEqual(first.requestID, second.requestID)
        func answer(_ read: ControlMessage, _ flag: LinkJSON) throws -> ControlMessage {
            try ControlMessage(.state, [
                .init("id", .string(try XCTUnwrap(read.requestID))), .init("v", .integer(1)),
                .init("sections", .object([.init("assistants", .object([.init(AssistantDiscovery.pushRoute, flag)]))]))
            ])
        }
        discovery.take(try answer(first, .bool(true)), now: 10_001)
        XCTAssertFalse(discovery.supported)
        discovery.take(try answer(second, .string("true")), now: 10_002)
        discovery.take(try answer(second, .bool(true)), now: 10_003)
        XCTAssertFalse(discovery.supported)
        XCTAssertTrue(discovery.finished)
        var silent = PushRouteDiscovery()
        for now: Int64 in [0, 10_000, 30_000] { XCTAssertNotNil(silent.next(now: now)) }
        XCTAssertNil(silent.next(now: 60_000))
        XCTAssertNil(silent.next(now: 120_000))
        XCTAssertTrue(silent.finished)
    }
}
