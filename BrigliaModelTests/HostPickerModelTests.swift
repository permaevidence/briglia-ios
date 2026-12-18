import BrigliaLink
import XCTest

/// The OpenRouter host picker (plan `PHONE_OR_HOST_PICKER_PLAN.md` v4, §3,
/// §8.1, §8.7, §9.1, §10.1–§10.2) in the pure parts: the listing's reader,
/// the listing slot beside the document, the causal authority (readings,
/// settlements), the request built from it, the retry budget, and the
/// page's marks and words. `RemoteDesk` is driven directly, as `PhoneHost`
/// drives it.
final class HostPickerModelTests: XCTestCase {
    private let scope = ChatScope(assistant: "aa", device: "dd", wipe: 1)

    // MARK: Messages

    private func hostsSection(model: String = "deepseek/deepseek-v4.1-flash-1017", basis: String, state: String = "auto_pinned",
                              listing: String? = nil, rows: [LinkJSON] = [], pinned: [String] = [], applies: Bool = true,
                              names: [String] = ["Together"]) -> LinkJSON {
        guard applies else { return .object([.init("applies", .bool(false))]) }
        var members: [LinkJSON.Member] = [
            .init("applies", .bool(true)), .init("model", .string(model)), .init("state", .string(state)),
            .init("hosts", .array(names.map { .string($0) })), .init("choices", .array([.string("default"), .string("automatic")])),
            .init("preset_host", .string("Together")), .init("basis", .string(basis)),
        ]
        if let listing {
            members += [.init("listing", .string(listing)), .init("rows", .array(rows)), .init("rows_total", .integer(Int64(rows.count))),
                        .init("pinned", .array(pinned.map { .string($0) })), .init("lanes_bypassed", .bool(false))]
        }
        return .object(members)
    }

    private func row(_ slug: String, _ name: String, preset: Bool = false, inMicro: Int64 = 130_000) -> LinkJSON {
        var members: [LinkJSON.Member] = [.init("slug", .string(slug)), .init("name", .string(name)), .init("in_micro", .integer(inMicro)),
                                          .init("out_micro", .integer(440_000)), .init("uptime_bp", .integer(9_970))]
        if preset { members.append(.init("preset", .bool(true))) }
        return .object(members)
    }

    private var standardRows: [LinkJSON] { [row("together", "Together", preset: true), row("deepinfra", "DeepInfra"), row("novita", "Novita")] }

    private func state(_ id: String, _ hosts: LinkJSON) -> ControlMessage {
        try! ControlMessage(.state, [.init("id", .string(id)), .init("v", .integer(1)), .init("sections", .object([.init("hosts", hosts)]))])
    }

    private func result(_ id: String, ok: Bool = true, code: String = "applied") -> ControlMessage {
        try! ControlMessage(.result, [.init("id", .string(id)), .init("ok", .bool(ok)), .init("code", .string(code)), .init("lines", .array([]))])
    }

    // MARK: Driving the desk

    /// A desk on a chat, the page open, with an accepted document (basis
    /// `basis`) and a matching listing.
    private func ready(basis: String = "or-1") -> RemoteDesk {
        var desk = RemoteDesk()
        desk.turn(to: scope)
        desk.hostPicker(open: true)
        document(&desk, "d0", basis: basis)
        desk.hostTick(now: 1_000)
        XCTAssertTrue(desk.shouldAskListing(now: 1_000), "the page asks a listing once the document is in")
        listing(&desk, "l0", basis: basis)
        return desk
    }

    private func document(_ desk: inout RemoteDesk, _ id: String, basis: String, state hostState: String = "auto_pinned", now: Int64 = 0) {
        desk.asking(id, now: now)
        XCTAssertTrue(desk.took(state: state(id, hostsSection(basis: basis, state: hostState)), now: now), "document \(id) taken")
    }

    private func listing(_ desk: inout RemoteDesk, _ id: String, basis: String, listing word: String? = "ok", pinned: [String] = []) {
        desk.askingListing(id, now: 1_000)
        XCTAssertTrue(desk.took(listing: state(id, hostsSection(basis: basis, listing: word, rows: standardRows, pinned: pinned))), "listing \(id) taken")
    }

    /// A host press handed to the link (as `PhoneHost.ask` does).
    @discardableResult
    private func press(_ desk: inout RemoteDesk, _ value: String, id: String) -> RouteChange? {
        guard let built = desk.hostRoute(value) else { return nil }
        desk.asked(.route(built), id: id, tag: UUID(), now: 2_000, sent: true)
        return built
    }

    // MARK: Reading the listing

    /// AH-P: members of a wrong type are absent; a row without a slug a
    /// phone may name, or seen twice, is dropped; figures out of range are
    /// absent; an unknown listing word is no listing.
    func testListingIsReadStrictly() throws {
        let rows: [LinkJSON] = [
            row("together", "Together", preset: true),
            .object([.init("name", .string("No slug"))]),
            .object([.init("slug", .string("off")), .init("name", .string("Reserved"))]),
            .object([.init("slug", .string("Deep Infra")), .init("name", .string("Spaces"))]),
            row("deepinfra", "DeepInfra", inMicro: -5),
            row("deepinfra", "Twice"),
            .object([.init("slug", .string("acme")), .init("name", .integer(3)), .init("uptime_bp", .integer(10_001)),
                     .init("speed_tps", .string("fast")), .init("context", .integer(0))]),
        ]
        let message = state("x", hostsSection(basis: "b", listing: "ok", rows: rows))
        let hosts = try XCTUnwrap(RemoteState.read(message)?.hosts)
        XCTAssertEqual(hosts.listing, "ok")
        XCTAssertEqual(hosts.rows.map(\.slug), ["together", "deepinfra", "acme"])
        XCTAssertNil(hosts.rows[1].inMicro, "a negative price is absent, not zero")
        XCTAssertEqual(hosts.rows[2].name, "acme", "a name of a wrong type falls back to the slug")
        XCTAssertNil(hosts.rows[2].uptimeBP)
        XCTAssertNil(hosts.rows[2].speedTPS)
        XCTAssertNil(hosts.rows[2].context)
        let odd = try XCTUnwrap(RemoteState.read(state("y", hostsSection(basis: "b", listing: "maybe")))?.hosts)
        XCTAssertNil(odd.listing, "an unknown listing word is read as no listing")
        XCTAssertEqual(RemoteMapping.words(for: "host_not_served"), "That company doesn't run this model any more. The list was refreshed.")
        XCTAssertEqual(RemoteMapping.words(for: "hosts_full"), "Your computer remembers a choice for too many models. Forget one on the computer.")
        XCTAssertEqual(RemoteMapping.words(for: "something_new"), "Your computer did not do this.")
    }

    // MARK: The listing slot (AH1, AH2/AH13, expiry)

    /// AH1: a listing `state` never replaces the document, and a document
    /// `state` never fills the listing slot.
    func testListingAndDocumentAreRoutedApart() {
        var desk = RemoteDesk()
        desk.turn(to: scope)
        desk.hostPicker(open: true)
        document(&desk, "d1", basis: "or-1")
        desk.hostTick(now: 1_000)
        desk.askingListing("l1", now: 1_000)
        let listingAnswer = state("l1", hostsSection(model: "other/model", basis: "or-9", listing: "ok", rows: standardRows))
        XCTAssertFalse(desk.took(state: listingAnswer, now: 1_100), "a listing answer was taken as the document")
        XCTAssertEqual(desk.state?.hosts?.basis, "or-1")
        desk.asking("d2", now: 1_200)
        XCTAssertFalse(desk.took(listing: state("d2", hostsSection(basis: "or-2", listing: "ok", rows: standardRows))), "a document filled the listing")
        XCTAssertTrue(desk.took(listing: listingAnswer))
        XCTAssertEqual(desk.state?.hosts?.basis, "or-1", "the listing replaced the document")
        XCTAssertEqual(desk.report.hostPicker.listing?.model, "other/model")
    }

    /// AH13 (AH2): a listing answered after its session closed is dropped;
    /// a listing with no answer in 45 s says so.
    func testListingWithdrawnAndExpired() {
        var desk = RemoteDesk()
        desk.turn(to: scope)
        desk.hostPicker(open: true)
        document(&desk, "d1", basis: "or-1")
        desk.askingListing("l1", now: 1_000)
        desk.hostSessionClosed(now: 1_500)
        XCTAssertFalse(desk.took(listing: state("l1", hostsSection(basis: "or-1", listing: "ok", rows: standardRows))))
        XCTAssertNil(desk.report.hostPicker.listing)
        desk.askingListing("l2", now: 2_000)
        desk.expireInquiries(now: 2_000 + RemoteDesk.inquiryMilliseconds)
        XCTAssertTrue(desk.report.hostPicker.listingNoAnswer)
        XCTAssertFalse(desk.took(listing: state("l2", hostsSection(basis: "or-1", listing: "ok", rows: standardRows))), "an expired listing was taken")
        desk.askingListing("l3", now: 3_000)
        desk.turn(to: ChatScope(assistant: "aa", device: "dd", wipe: 2))
        XCTAssertFalse(desk.took(listing: state("l3", hostsSection(basis: "or-1", listing: "ok", rows: standardRows))), "a listing of the chat before was taken")
    }

    /// Listing asks are spaced by at least a second.
    func testListingSpacing() {
        var desk = ready()
        desk.hostRetry()
        XCTAssertFalse(desk.shouldAskListing(now: 1_500), "nothing is missing: no listing is wanted")
        desk.hostPicker(open: true)
        desk.hostTick(now: 1_500)
        XCTAssertFalse(desk.shouldAskListing(now: 1_500), "asked again within a second of the last listing")
        XCTAssertTrue(desk.shouldAskListing(now: 2_000))
    }

    // MARK: The request (AH3, AH4, AH6)

    /// AH3, AH4: a company is asked for only when the matching listing
    /// offered it, with the authority's model and basis and nothing else.
    func testRequestIsBuiltFromTheAuthority() throws {
        var desk = ready(basis: "or-1")
        XCTAssertNil(desk.hostRoute("fireworks"), "a company the listing did not offer")
        XCTAssertNil(desk.hostRoute("off"))
        let built = try XCTUnwrap(desk.hostRoute("deepinfra"))
        XCTAssertEqual(built.expect, RemoteState.Route(provider: "openrouter", model: "deepseek/deepseek-v4.1-flash-1017", basis: "or-1"))
        let message = try XCTUnwrap(built.message(id: "r1"))
        XCTAssertEqual(message.text("host"), "deepinfra")
        XCTAssertEqual(message.value("expect")?.members?.map(\.name), ["provider", "model", "basis"])
        _ = press(&desk, "deepinfra", id: "r1")
        XCTAssertNil(desk.hostRoute("automatic"), "a second press while the first waits")
    }

    /// AH4: the basis is the authority's, also when the displayed document
    /// is older than the reading that holds authority.
    func testBasisIsTheAuthoritysNotTheDisplayedDocuments() {
        var desk = ready(basis: "or-1")
        desk.askingListing("l2", now: 2_000)
        XCTAssertTrue(desk.took(listing: state("l2", hostsSection(basis: "or-2", listing: "ok", rows: standardRows))))
        XCTAssertEqual(desk.state?.hosts?.basis, "or-1", "the displayed document")
        XCTAssertEqual(desk.hostRoute("automatic")?.expect.basis, "or-2")
        XCTAssertEqual(desk.hostRoute("deepinfra")?.expect.basis, "or-2")
    }

    /// AH6: the preset company's row is asked for as `default`.
    func testPresetRowSendsDefault() {
        let preset = RemoteState.HostRow(slug: "together", name: "Together", preset: true)
        let other = RemoteState.HostRow(slug: "deepinfra", name: "DeepInfra")
        XCTAssertEqual(RemoteMapping.hostChoiceValue(preset), "default")
        XCTAssertEqual(RemoteMapping.hostChoiceValue(other), "deepinfra")
    }

    // MARK: Authority (AH9–AH12e, AH14, AH21–AH23)

    /// AH21: right after `applied`, `stale` or `pending`, every host action
    /// is disabled until a reading asked after the result arrives; no
    /// request with the old basis is built.
    func testSettlementFencesEveryEarlierReading() {
        for code in ["applied", "stale", "pending"] {
            var desk = ready(basis: "or-1")
            press(&desk, "deepinfra", id: "r1")
            XCTAssertTrue(desk.took(result: result("r1", ok: code != "stale", code: code), now: 3_000))
            XCTAssertNil(desk.hostRoute("default"), "\(code): Recommended built on a pre-result reading")
            XCTAssertNil(desk.hostRoute("automatic"), "\(code): Automatic built on a pre-result reading")
            XCTAssertFalse(desk.report.hostPicker.actionsEnabled)
            document(&desk, "d9", basis: code == "applied" ? "or-2" : "or-1")
            XCTAssertEqual(desk.hostRoute("automatic")?.expect.basis, code == "applied" ? "or-2" : "or-1", "\(code): a fresh reading restores the actions")
        }
    }

    /// AH22: a document asked before a settlement and arriving after it is
    /// shown but grants no authority.
    func testDocumentAskedBeforeASettlement() {
        var desk = ready(basis: "or-1")
        press(&desk, "deepinfra", id: "r1")
        desk.asking("d5", now: 2_500)
        XCTAssertTrue(desk.took(result: result("r1"), now: 3_000))
        XCTAssertTrue(desk.took(state: state("d5", hostsSection(basis: "or-1")), now: 3_100))
        XCTAssertEqual(desk.state?.hosts?.basis, "or-1", "the document is shown")
        XCTAssertNil(desk.hostAuthority, "a document asked before the settlement grants authority")
    }

    /// AH23: two documents with reversed snapshots. Both accepted (D1
    /// first): no authority, then a fresh document restores it; D2 first:
    /// D1's later reply is dropped and changes nothing.
    func testReversedSnapshots() {
        var desk = ready(basis: "or-0")
        desk.asking("d1", now: 4_000)
        desk.asking("d2", now: 4_000)
        XCTAssertTrue(desk.took(state: state("d1", hostsSection(basis: "or-2")), now: 4_100))
        XCTAssertTrue(desk.took(state: state("d2", hostsSection(basis: "or-1")), now: 4_200))
        XCTAssertNil(desk.hostAuthority, "two overlapping disagreeing readings: one was taken as authority")
        XCTAssertNil(desk.hostRoute("automatic"))
        document(&desk, "d3", basis: "or-2")
        XCTAssertEqual(desk.hostRoute("automatic")?.expect.basis, "or-2")

        var other = ready(basis: "or-0")
        other.asking("d1", now: 4_000)
        other.asking("d2", now: 4_000)
        XCTAssertTrue(other.took(state: state("d2", hostsSection(basis: "or-1")), now: 4_100))
        let before = other.report
        XCTAssertFalse(other.took(state: state("d1", hostsSection(basis: "or-2")), now: 4_200), "D1 after D2 was taken")
        XCTAssertEqual(other.report, before, "the dropped D1 reply changed the display or the authority")
    }

    /// AH12a: a listing asked later but snapshotted earlier, arriving after
    /// a newer document that disagrees: not actionable, in both orders; no
    /// request with its basis.
    func testLaterAskedEarlierSnapshotListing() {
        for documentFirst in [true, false] {
            var desk = ready(basis: "or-0")
            desk.asking("d1", now: 5_000)
            desk.askingListing("l1", now: 5_000)
            let doc = state("d1", hostsSection(basis: "or-2"))
            let list = state("l1", hostsSection(basis: "or-1", listing: "ok", rows: standardRows))
            if documentFirst {
                XCTAssertTrue(desk.took(state: doc, now: 5_100)); XCTAssertTrue(desk.took(listing: list))
            } else {
                XCTAssertTrue(desk.took(listing: list)); XCTAssertTrue(desk.took(state: doc, now: 5_100))
            }
            XCTAssertNil(desk.hostRoute("deepinfra"), "a row was built on a disagreeing listing (document first: \(documentFirst))")
            XCTAssertNotEqual(desk.hostRoute("automatic")?.expect.basis, "or-1", "the listing's basis was used")
        }
    }

    /// AH12b: an earlier-asked listing that is in fact fresher than the
    /// document: no authority, a refetch, then agreement and a request.
    func testFresherListingConvergesAfterRefetch() {
        var desk = ready(basis: "or-0")
        desk.askingListing("l1", now: 6_000)
        desk.asking("d1", now: 6_000)
        XCTAssertTrue(desk.took(state: state("d1", hostsSection(basis: "or-1")), now: 6_100))
        XCTAssertTrue(desk.took(listing: state("l1", hostsSection(basis: "or-2", listing: "ok", rows: standardRows))))
        XCTAssertNil(desk.hostRoute("deepinfra"))
        desk.hostTick(now: 6_200)
        XCTAssertTrue(desk.wantsState || desk.shouldAskListing(now: 7_300), "nothing was asked again")
        document(&desk, "d2", basis: "or-2", now: 7_300)
        listing(&desk, "l2", basis: "or-2")
        XCTAssertEqual(desk.hostRoute("deepinfra")?.expect.basis, "or-2")
    }

    /// AH12e: a host result settling while a listing is in flight retires
    /// that listing on arrival.
    func testSettlementRetiresListingInFlight() {
        var desk = ready(basis: "or-1")
        press(&desk, "deepinfra", id: "r1")
        desk.askingListing("l2", now: 2_100)
        XCTAssertTrue(desk.took(result: result("r1"), now: 2_200))
        XCTAssertTrue(desk.took(listing: state("l2", hostsSection(basis: "or-2", listing: "ok", rows: standardRows))))
        XCTAssertNil(desk.hostRoute("novita"), "a listing asked before the settlement was used")
    }

    /// AH9: two consecutive choices without leaving the page: the second
    /// uses the refreshed basis.
    func testTwoChoicesInARow() {
        var desk = ready(basis: "or-1")
        XCTAssertEqual(press(&desk, "deepinfra", id: "r1")?.expect.basis, "or-1")
        XCTAssertTrue(desk.took(result: result("r1"), now: 3_000))
        desk.hostTick(now: 3_000)
        XCTAssertTrue(desk.wantsState, "the page did not ask a new document after the result")
        document(&desk, "d2", basis: "or-2", state: "user_host", now: 3_100)
        desk.hostTick(now: 3_200)
        listing(&desk, "l2", basis: "or-2", pinned: ["deepinfra"])
        XCTAssertEqual(press(&desk, "novita", id: "r2")?.expect.basis, "or-2")
    }

    /// AH10, AH11: a change elsewhere (or the D10 completion) seen through
    /// a new document retires the listing and asks a new one.
    func testDocumentChangeRetiresListing() {
        var desk = ready(basis: "or-1")
        document(&desk, "d2", basis: "or-3", state: "auto_pinned", now: 3_000)
        XCTAssertFalse(desk.report.hostPicker.listingMatches)
        XCTAssertNil(desk.hostRoute("deepinfra"))
        XCTAssertEqual(desk.hostRoute("automatic")?.expect.basis, "or-3", "Recommended and Automatic follow the new document")
        desk.hostTick(now: 3_000)
        XCTAssertTrue(desk.shouldAskListing(now: 3_000))
    }

    /// AH38: a company refused as no longer serving the model (nothing
    /// changed, the basis is the same): the list it was picked from is
    /// retired and asked again; until then no company row is possible.
    func testRefusalRetiresTheListEvenWithTheSameBasis() {
        var desk = ready(basis: "or-1")
        press(&desk, "deepinfra", id: "r1")
        XCTAssertTrue(desk.took(result: result("r1", ok: false, code: "host_not_served"), now: 3_000))
        document(&desk, "d2", basis: "or-1", now: 3_100)
        XCTAssertNotNil(desk.hostRoute("automatic"), "the fresh document restores Recommended and Automatic")
        XCTAssertNil(desk.hostRoute("novita"), "a row of the list from before the refusal is still offered")
        XCTAssertFalse(desk.report.hostPicker.rowsEnabled)
        desk.hostTick(now: 3_200)
        XCTAssertTrue(desk.shouldAskListing(now: 3_200), "the list is not asked again after the refusal")
        listing(&desk, "l2", basis: "or-1")
        XCTAssertNotNil(desk.hostRoute("novita"))
    }

    /// AH14: a staged (`pending`) choice keeps its note until a reading
    /// shows the change applied.
    func testPendingNoteStays() {
        var desk = ready(basis: "or-1")
        press(&desk, "deepinfra", id: "r1")
        XCTAssertTrue(desk.took(result: result("r1", code: "pending"), now: 3_000))
        document(&desk, "d2", basis: "or-1", now: 3_100)
        let view = RemoteMapping.view(desk.report)
        XCTAssertEqual(view.latest({ if case .route = $0 { return true }; return false })?.outcome, .done(code: "pending", lines: []))
    }

    // MARK: The budget (AH24–AH27)

    /// AH24: repeated invalidations with timely replies stop after four
    /// rounds; nothing more is asked.
    func testBudgetStopsAfterFourRounds() {
        var desk = ready(basis: "or-0")
        var now: Int64 = 10_000
        var basis = 1
        var rounds = 0
        for _ in 0..<10 {
            // Each listing is retired by a changed document before it is used.
            document(&desk, "d\(basis)", basis: "or-\(basis)", now: now)
            desk.hostTick(now: now)
            guard desk.shouldAskListing(now: now) else { break }
            rounds += 1
            desk.askingListing("l\(basis)", now: now)
            basis += 1
            document(&desk, "dd\(basis)", basis: "or-\(basis)", now: now + 100)
            XCTAssertTrue(desk.took(listing: state("l\(basis - 1)", hostsSection(basis: "or-\(basis - 1)", listing: "ok", rows: standardRows))))
            now += 1_500
            desk.hostTick(now: now)
        }
        XCTAssertLessThanOrEqual(rounds, RemoteDesk.hostRounds)
        XCTAssertTrue(desk.report.hostPicker.exhausted)
        XCTAssertFalse(desk.shouldAsk(now: now + 30_000), "a document was asked after the budget was spent")
        XCTAssertFalse(desk.shouldAskListing(now: now + 30_000))
        XCTAssertNil(desk.hostRoute("automatic"), "a choice is possible after the budget was spent")
    }

    /// AH25: a refresh document that never answers stops at 60 s.
    func testBudgetStopsAtSixtySeconds() {
        var desk = RemoteDesk()
        desk.turn(to: scope)
        desk.hostPicker(open: true)
        desk.asking("d1", now: 0)
        desk.hostTick(now: 1_000)
        XCTAssertFalse(desk.report.hostPicker.exhausted)
        desk.hostTick(now: 59_000)
        XCTAssertFalse(desk.report.hostPicker.exhausted)
        desk.hostTick(now: 1_000 + RemoteDesk.hostBudgetMilliseconds)
        XCTAssertTrue(desk.report.hostPicker.exhausted)
    }

    /// AH26: Try again and reopening reset the budget; a `state_changed`
    /// hint (or a document's arrival) does not.
    func testBudgetResets() {
        var desk = RemoteDesk()
        desk.turn(to: scope)
        desk.hostPicker(open: true)
        desk.asking("d1", now: 0)
        desk.hostTick(now: 0)
        desk.hostTick(now: RemoteDesk.hostBudgetMilliseconds)
        XCTAssertTrue(desk.report.hostPicker.exhausted)
        // A `state_changed` hint, then a late document's arrival.
        desk.wantsState = true
        XCTAssertFalse(desk.shouldAsk(now: 61_000), "a document was asked after the budget was spent")
        XCTAssertTrue(desk.took(state: state("d1", hostsSection(basis: "or-1")), now: 61_000))
        desk.hostTick(now: 61_000)
        XCTAssertTrue(desk.report.hostPicker.exhausted, "a hint or a document's arrival reset the budget")
        desk.hostRetry()
        XCTAssertFalse(desk.report.hostPicker.exhausted)
        XCTAssertTrue(desk.shouldAsk(now: 62_000), "after Try again the wanted document is asked")
        desk.asking("d2", now: 62_000)
        XCTAssertTrue(desk.took(state: state("d2", hostsSection(basis: "or-1")), now: 62_100))
        desk.hostTick(now: 62_200)
        XCTAssertTrue(desk.shouldAskListing(now: 62_200), "Try again started no round")
        desk.hostPicker(open: false)
        desk.hostPicker(open: true)
        XCTAssertFalse(desk.report.hostPicker.exhausted)
    }

    /// AH27: an older computer (no `listing` member): Recommended and
    /// Automatic under the same rule; no company row; the budget ends.
    func testOlderComputer() {
        var desk = RemoteDesk()
        desk.turn(to: scope)
        desk.hostPicker(open: true)
        document(&desk, "d1", basis: "or-1")
        desk.hostTick(now: 1_000)
        desk.askingListing("l1", now: 1_000)
        XCTAssertTrue(desk.took(listing: state("l1", hostsSection(basis: "or-1"))))
        XCTAssertTrue(desk.report.hostPicker.legacy)
        XCTAssertTrue(desk.hostRecovered)
        XCTAssertNil(desk.hostRoute("deepinfra"))
        XCTAssertEqual(desk.hostRoute("default")?.expect.basis, "or-1")
        press(&desk, "default", id: "r1")
        XCTAssertTrue(desk.took(result: result("r1"), now: 3_000))
        XCTAssertNil(desk.hostRoute("automatic"), "an older computer's Automatic skipped the authority rule")
    }

    // MARK: Codex round 1

    /// R1-1 (AH40): a session that closed takes its readings and its list
    /// with it; a document asked before it closed restores nothing; the new
    /// session's document restores Recommended/Automatic and its own list the
    /// rows.
    func testSessionCloseRetiresAuthorityAndList() {
        var desk = ready(basis: "or-1")
        desk.asking("d-old", now: 4_000)
        desk.hostSessionClosed(now: 4_100)
        desk.hostSessionOpened(now: 9_000)
        XCTAssertNil(desk.hostRoute("deepinfra"), "a company from the session before")
        XCTAssertNil(desk.hostRoute("automatic"), "an action before a reading of this session")
        XCTAssertFalse(desk.report.hostPicker.rowsEnabled)
        XCTAssertTrue(desk.took(state: state("d-old", hostsSection(basis: "or-1")), now: 9_100))
        XCTAssertNil(desk.hostRoute("automatic"), "a document asked in the session before restored authority")
        document(&desk, "d-new", basis: "or-1", now: 9_200)
        XCTAssertEqual(desk.hostRoute("automatic")?.expect.basis, "or-1")
        XCTAssertNil(desk.hostRoute("deepinfra"), "the list of the session before is offered")
        XCTAssertFalse(desk.hostRecovered)
        desk.hostTick(now: 9_300)
        XCTAssertTrue(desk.shouldAskListing(now: 9_300), "no new list is asked in the new session")
        listing(&desk, "l-new", basis: "or-1")
        XCTAssertNotNil(desk.hostRoute("deepinfra"))
    }

    /// R1-2 (AH41): time offline is not spent from a running budget.
    func testOfflineTimeIsNotSpent() {
        var desk = ready(basis: "or-1")
        desk.hostRetry()
        document(&desk, "d2", basis: "or-2", now: 9_000)
        desk.hostTick(now: 10_000)
        desk.askingListing("l2", now: 10_000)
        desk.hostSessionClosed(now: 11_000)
        desk.hostSessionOpened(now: 80_000)
        desk.wantsState = true
        desk.hostTick(now: 80_000)
        XCTAssertFalse(desk.report.hostPicker.exhausted, "the budget was spent while offline")
        XCTAssertTrue(desk.shouldAsk(now: 80_000), "the reconnect document is refused")
        desk.hostTick(now: 80_000 + RemoteDesk.hostBudgetMilliseconds)
        XCTAssertTrue(desk.report.hostPicker.exhausted, "the online budget no longer ends")
    }

    /// R1-3b (AH42): a listing of another model than the displayed document
    /// enables nothing until the document catches up, and the document is
    /// asked again.
    func testNoChoiceUnderAnotherModelsName() {
        var desk = ready(basis: "or-1")
        desk.askingListing("l2", now: 2_000)
        XCTAssertTrue(desk.took(listing: state("l2", hostsSection(model: "x-ai/grok-5", basis: "or-9", listing: "failed"))))
        XCTAssertEqual(desk.hostAuthority?.model, "x-ai/grok-5")
        XCTAssertNil(desk.hostRoute("automatic"), "Automatic enabled under the displayed model's name for another model")
        XCTAssertFalse(desk.report.hostPicker.actionsEnabled)
        desk.hostTick(now: 3_000)
        XCTAssertTrue(desk.wantsState, "the document is not asked again")
        desk.asking("d2", now: 3_000)
        XCTAssertTrue(desk.took(state: state("d2", hostsSection(model: "x-ai/grok-5", basis: "or-9")), now: 3_100))
        XCTAssertEqual(desk.hostRoute("automatic")?.expect.model, "x-ai/grok-5")
    }

    /// R1-3a (AH43): marks only from a listing of the displayed view; a
    /// newer document's current choice is shown, the old list unmarked; the
    /// same during exhaustion.
    func testMarksComeFromTheDisplayedView() {
        var desk = ready(basis: "or-1")
        desk.askingListing("l2", now: 2_000)
        XCTAssertTrue(desk.took(listing: state("l2", hostsSection(basis: "or-1", state: "user_host", listing: "ok", rows: standardRows, pinned: ["deepinfra"]))))
        var page = RemoteMapping.hostPage(RemoteMapping.view(desk.report))
        XCTAssertEqual(page.current.row, "deepinfra")
        desk.asking("d3", now: 3_000)
        XCTAssertTrue(desk.took(state: state("d3", hostsSection(basis: "or-2", state: "user_host", names: ["Novita"])), now: 3_100))
        page = RemoteMapping.hostPage(RemoteMapping.view(desk.report))
        XCTAssertNil(page.current.row, "the superseded list's pin decorates the newer document")
        XCTAssertEqual(page.current.line, "Current choice: Novita (set on your computer)", "the newer document's current choice is not shown")
        XCTAssertFalse(page.rowsCurrent)
        XCTAssertTrue(page.updating, "no Updating… while the list does not match")
        desk.hostTick(now: 3_200)
        desk.hostTick(now: 3_200 + RemoteDesk.hostBudgetMilliseconds)
        page = RemoteMapping.hostPage(RemoteMapping.view(desk.report))
        XCTAssertTrue(desk.report.hostPicker.exhausted)
        XCTAssertNil(page.current.row, "exhausted: the old list's mark is shown")
    }

    /// Note (AH44): a malformed `listing` member is not an older computer.
    func testMalformedListingIsNotLegacy() {
        var desk = RemoteDesk()
        desk.turn(to: scope)
        desk.hostPicker(open: true)
        document(&desk, "d1", basis: "or-1")
        desk.askingListing("l1", now: 1_000)
        XCTAssertTrue(desk.took(listing: state("l1", hostsSection(basis: "or-1", listing: "maybe"))))
        XCTAssertFalse(desk.hostLegacy)
        let page = RemoteMapping.hostPage(RemoteMapping.view(desk.report))
        XCTAssertFalse(page.legacy)
        XCTAssertTrue(page.listFailed, "a malformed answer shows no error with Try again")
    }

    /// Note (AH45): a waiting (`pending`) choice says it applied once a
    /// document asked after its answer shows it.
    func testPendingChoiceSaysWhenApplied() {
        var desk = ready(basis: "or-1")
        press(&desk, "automatic", id: "r1")
        XCTAssertTrue(desk.took(result: result("r1", code: "pending"), now: 3_000))
        document(&desk, "d2", basis: "or-1", state: "auto_pinned", now: 3_100)
        var view = RemoteMapping.view(desk.report)
        var pressView = view.latest({ if case .route = $0 { return true }; return false })!
        XCTAssertFalse(RemoteMapping.hostPressApplied(pressView, view: view), "said applied before the reading shows it")
        document(&desk, "d3", basis: "or-2", state: "user_automatic", now: 5_000)
        view = RemoteMapping.view(desk.report)
        pressView = view.latest({ if case .route = $0 { return true }; return false })!
        XCTAssertTrue(RemoteMapping.hostPressApplied(pressView, view: view))
        // (Codex round 2, note 1) a later reading of another model proves nothing.
        var other = ready(basis: "or-1")
        press(&other, "automatic", id: "r2")
        XCTAssertTrue(other.took(result: result("r2", code: "pending"), now: 3_000))
        other.asking("d9", now: 5_000)
        XCTAssertTrue(other.took(state: state("d9", hostsSection(model: "x-ai/grok-5", basis: "or-7", state: "user_automatic")), now: 5_100))
        let otherView = RemoteMapping.view(other.report)
        let otherPress = otherView.latest({ if case .route = $0 { return true }; return false })!
        XCTAssertFalse(RemoteMapping.hostPressApplied(otherPress, view: otherView), "a reading of another model says the choice applied")
    }

    /// (Codex round 2, note 2) a list of another model is never called this
    /// model's empty list.
    func testOtherModelsListIsNotThisModelsEmptyList() {
        var desk = ready(basis: "or-1")
        desk.askingListing("l2", now: 2_000)
        XCTAssertTrue(desk.took(listing: state("l2", hostsSection(model: "x-ai/grok-5", basis: "or-9", listing: "ok"))))
        let page = RemoteMapping.hostPage(RemoteMapping.view(desk.report))
        XCTAssertFalse(page.listedForModel)
        XCTAssertTrue(page.updating)
    }

    // MARK: Marks and words (AH5, AH7, AH8)

    /// AH5: the current choice for every host state, by slug.
    func testCurrentChoiceForEveryState() {
        let rows = [RemoteState.HostRow(slug: "together", name: "Together", preset: true), RemoteState.HostRow(slug: "deepinfra", name: "DeepInfra")]
        func current(_ state: String, _ pinned: [String], hosts: [String] = [], truncated: Bool = false) -> RemoteMapping.HostCurrent {
            RemoteMapping.hostCurrent(state: state, pinned: pinned, pinnedTruncated: truncated, rows: rows, hosts: hosts)
        }
        XCTAssertEqual(current("user_host", ["deepinfra"], hosts: ["Together"]).row, "deepinfra", "marked by slug, not by the name the document gives")
        XCTAssertTrue(current("user_host", ["together"]).recommended)
        XCTAssertNotNil(current("user_host", ["deepinfra/turbo"]).line)
        XCTAssertNotNil(current("user_host", ["deepinfra", "novita"]).line)
        XCTAssertTrue(current("user_host", ["deepinfra"], truncated: true).line?.hasSuffix("… (set on your computer)") == true)
        XCTAssertTrue(current("auto_pinned", ["together"]).recommended)
        // Without a list (a failed one): the document's names tell the preset company.
        let noList = RemoteMapping.hostCurrent(state: "auto_pinned", pinned: ["together"], pinnedTruncated: false, rows: [], hosts: ["Together"], presetHost: "Together")
        XCTAssertTrue(noList.recommended)
        XCTAssertNil(noList.line, "the preset company shown as a choice made on the computer")
        XCTAssertEqual(RemoteMapping.title(.route(RouteChange(change: .host("deepinfra"), expect: RemoteState.Route()))), "Hosted by: deepinfra")
        XCTAssertEqual(current("auto_pinned", ["deepinfra"]).row, "deepinfra")
        XCTAssertTrue(current("user_automatic", []).automatic)
        XCTAssertTrue(current("released", [], hosts: ["novita"]).automatic)
        XCTAssertNil(current("released", [], hosts: ["Together"]).row, "a released host was marked")
        XCTAssertTrue(current("none", []).automatic)
        XCTAssertTrue(current("auto_unavailable", []).automatic)
        let will = current("auto_will_pin", [])
        XCTAssertFalse(will.automatic || will.recommended || will.row != nil)
        let upgrade = current("upgrade_pending", [])
        XCTAssertTrue(upgrade.automatic)
        XCTAssertFalse(upgrade.recommended, "upgrade_pending checked Recommended")
        XCTAssertNotNil(upgrade.note)
        for word in ["corrupt", "unsupported"] {
            let unreadable = current(word, ["deepinfra"])
            XCTAssertFalse(unreadable.automatic || unreadable.recommended || unreadable.row != nil)
        }
        XCTAssertNotNil(current("pending_legacy", ["DeepInfra"]).line)
    }

    /// AH7: an older computer's answer is "legacy", with no rows.
    func testOlderComputerShowsTheUpdateNote() {
        var desk = RemoteDesk()
        desk.turn(to: scope)
        desk.hostPicker(open: true)
        document(&desk, "d1", basis: "or-1")
        desk.askingListing("l1", now: 1_000)
        XCTAssertTrue(desk.took(listing: state("l1", hostsSection(basis: "or-1"))))
        let picker = desk.report.hostPicker
        XCTAssertTrue(picker.legacy)
        XCTAssertEqual(picker.listing?.rows, [])
        XCTAssertFalse(picker.rowsEnabled)
    }

    /// AH8: prices in the locale's way; every new word has its Italian.
    func testPricesAndItalian() {
        XCTAssertEqual(RemoteMapping.price(130_000, locale: Locale(identifier: "en_US")), "$0.13")
        XCTAssertEqual(RemoteMapping.price(130_000, locale: Locale(identifier: "it_IT")), "$0,13")
        XCTAssertEqual(RemoteMapping.price(75, locale: Locale(identifier: "en_US")), "$0.000075")
        XCTAssertEqual(RemoteMapping.price(150_000_000, locale: Locale(identifier: "en_US")), "$150.00")
        XCTAssertEqual(RemoteMapping.contextText(1_000_000), "1M")
        XCTAssertEqual(RemoteMapping.contextText(131_072), "131K")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try? Data(contentsOf: root.appendingPathComponent("Briglia/it.lproj/Localizable.strings"))
        let table = data.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: String] } ?? [:]
        let keys = [
            "Connect to your computer to change this.", "Couldn't get a steady reading from your computer, so nothing can be changed right now.",
            "Updating…", "%@ · Recommended", "Update Briglia on your computer to choose a specific company.",
            "OpenRouter lists no other companies for this model.", "Couldn't get the list from OpenRouter.", "Your computer didn't answer.",
            "Asking OpenRouter…", "Current choice: %@ (set on your computer)", "%@ in · %@ out per 1M tokens", "%@%% up",
            "about %lld tokens/s", "slower than usual", "Chosen by OpenRouter", "Being applied…", "Not readable: choose again",
            "That company doesn't run this model any more. The list was refreshed.", "Your computer remembers a choice for too many models. Forget one on the computer.",
            "Each model remembers its own choice. Prices are OpenRouter's, per million tokens. If the chosen company stops working, replies fail until you choose again.",
            "While a company is chosen, helpers use the main model.", "Try again",
        ]
        let missing = keys.filter { table[$0] == nil }
        XCTAssertEqual(missing, [], "no Italian for these")
        XCTAssertFalse((table["Couldn't get a steady reading from your computer, so nothing can be changed right now."] ?? "").contains("Non è stato cambiato"),
                       "the exhaustion note claims nothing was changed")
    }
}
