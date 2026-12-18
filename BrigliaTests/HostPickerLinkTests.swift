import BrigliaLink
import XCTest

/// (Host picker) the host's side of the Hosted by page against the test
/// peer: the listing form on the wire, its answer routed to the listing
/// slot, and a host press built from the authoritative reading (never from
/// the route the screen passed).
final class HostPickerLinkTests: XCTestCase {
    private var world: TestWorld!
    private var phone: TestPhone!

    override func setUp() async throws {
        world = TestWorld(clock: ManualClock())
        phone = TestPhone(world: world)
    }

    override func tearDown() async throws {
        await phone.host.stop()
        phone = nil
        world = nil
    }

    private func paired() async throws {
        await phone.host.start()
        try await phone.host.pair(payload: try world.offer())
        await until("paired and reconciled") {
            let snapshot = await self.phone.snapshot
            return snapshot.phase == .paired && snapshot.reconciled
        }
    }

    private var requests: [ControlMessage] { world.act { _, assistant, _ in assistant.requests } }
    private func requests(_ type: ControlType) -> [ControlMessage] { requests.filter { $0.type == type } }

    /// The peer's `hosts` section as the new computer writes it in the
    /// listing form (its documents carry the same members: harmless).
    private func listingSection(basis: String) -> LinkJSON {
        func row(_ slug: String, _ name: String, preset: Bool = false) -> LinkJSON {
            var members: [LinkJSON.Member] = [.init("slug", .string(slug)), .init("name", .string(name)), .init("in_micro", .integer(130_000)),
                                              .init("out_micro", .integer(440_000))]
            if preset { members.append(.init("preset", .bool(true))) }
            return .object(members)
        }
        return .object([
            .init("applies", .bool(true)), .init("model", .string("deepseek/deepseek-v4.1-flash-1017")), .init("state", .string("auto_pinned")),
            .init("hosts", .array([.string("Together")])), .init("choices", .array([.string("default"), .string("automatic"), .string("pin")])),
            .init("preset_host", .string("Together")), .init("basis", .string(basis)), .init("listing", .string("ok")),
            .init("rows", .array([row("together", "Together", preset: true), row("deepinfra", "DeepInfra")])),
            .init("rows_total", .integer(2)), .init("pinned", .array([.string("together")])), .init("lanes_bypassed", .bool(false)),
        ])
    }

    /// HL1: the page open asks the listing form exactly (`["hosts"]`,
    /// `openrouter`, no `server`), takes its answer into the listing slot,
    /// and a company press is sent with the authority's basis, not the one
    /// the screen passed; a company the listing did not offer is not asked.
    func testHostPressIsBuiltFromTheAuthority() async throws {
        world.act { _, assistant, _ in assistant.stateSections["hosts"] = self.listingSection(basis: "or-auth") }
        try await paired()
        let scope = await phone.snapshot.scope
        await phone.host.hostPicker(open: true, scope: scope)
        await phone.pass(seconds: 3)
        await until("the listing arrived") { await self.phone.snapshot.remote.hostPicker.rowsEnabled }
        let asked = requests(.stateGet).filter { ($0.value("sections")?.arrayValue ?? []).count == 1 }
        XCTAssertEqual(asked.count, 1, "the listing form was not asked once")
        if let listing = asked.first {
            XCTAssertEqual(listing.value("sections"), .array([.string("hosts")]))
            XCTAssertEqual(listing.text("provider"), "openrouter")
            XCTAssertNil(listing.value("server"))
        }
        let screen = RemoteState.Route(provider: "openrouter", model: "deepseek/deepseek-v4.1-flash-1017", effort: "high", basis: "or-SCREEN")
        let other = await phone.host.ask(.route(RouteChange(change: .host("fireworks"), expect: screen)), tag: UUID(), scope: scope)
        XCTAssertFalse(other, "a company the listing did not offer was asked")
        world.act { _, assistant, _ in assistant.resultFor = { _ in (true, "applied", []) } }
        let tag = UUID()
        let sent = await phone.host.ask(.route(RouteChange(change: .host("deepinfra"), expect: screen)), tag: tag, scope: scope)
        XCTAssertTrue(sent)
        await until("sent") { self.requests(.routeSet).count == 1 }
        let routeSet = try XCTUnwrap(requests(.routeSet).first)
        XCTAssertEqual(routeSet.text("host"), "deepinfra")
        XCTAssertEqual(routeSet.value("expect")?.member("basis")?.stringValue, "or-auth", "the screen's basis was sent")
        XCTAssertNil(routeSet.value("expect")?.member("effort"), "a host change names only provider, model and basis")
    }
    /// HL2 (Codex round 1, finding 1): with a list already taken, the session
    /// closes: nothing of it stays usable while offline, and after the
    /// session is back a choice needs this session's readings (a new
    /// listing is asked).
    func testReconnectNeedsReadingsOfTheNewSession() async throws {
        world.act { _, assistant, _ in assistant.stateSections["hosts"] = self.listingSection(basis: "or-auth") }
        try await paired()
        let scope = await phone.snapshot.scope
        await phone.host.hostPicker(open: true, scope: scope)
        await phone.pass(seconds: 3)
        await until("the listing arrived") { await self.phone.snapshot.remote.hostPicker.rowsEnabled }
        let listingsBefore = requests(.stateGet).filter { ($0.value("sections")?.arrayValue ?? []).count == 1 }.count
        world.setOffline(true)
        world.dropConnections()
        await until("the phone knows it is offline") { await self.phone.snapshot.relaysUp == 0 }
        await phone.pass(seconds: 1)
        let offline = await phone.snapshot.remote.hostPicker
        XCTAssertFalse(offline.rowsEnabled, "the list of a closed session is usable")
        XCTAssertFalse(offline.actionsEnabled, "a choice is possible on a closed session's reading")
        world.setOffline(false)
        await phone.pass(seconds: 6)
        await until("the session is open again") { await self.phone.snapshot.reconciled }
        await until("a new listing was asked and taken") {
            await self.phone.pass(seconds: 1)
            let asked = self.requests(.stateGet).filter { ($0.value("sections")?.arrayValue ?? []).count == 1 }.count
            return asked > listingsBefore
        }
        await until("rows usable again") { await self.phone.snapshot.remote.hostPicker.rowsEnabled }
    }
}
