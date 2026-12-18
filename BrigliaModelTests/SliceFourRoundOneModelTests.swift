import BrigliaLink
import XCTest

/// Codex's review of the app's fourth slice, round 1: R3, R4 and R7, in the
/// pure state the provider pages hold (`ProviderForms.swift`).
final class SliceFourRoundOneModelTests: XCTestCase {
    private func server(_ id: String, address: String, revision: String) -> RemoteState.Server {
        RemoteState.Server(id: id, name: "Box", address: address, model: "m", responses: false, keySet: true, keyLastFour: "WXYZ",
                           revision: revision, active: false, effort: nil, pending: nil)
    }

    /// S4R1-M1 (R3). An edit keeps the revision and address it was loaded
    /// with, whatever a later document says; if the server is gone it is not
    /// saved as a new one; a chat change drops the form.
    func testServerEditKeepsItsBasis() throws {
        var form = ServerForm(editing: server("s1", address: "http://192.168.1.2/v1", revision: "r1"))
        form.name = "Renamed"
        let later = [server("s1", address: "http://192.168.1.9/v1", revision: "r2")]
        let ask = try XCTUnwrap(form.saveAsk(servers: later))
        guard case .serverSave(let id, let basis, _, _, _, _) = ask.kind else { return XCTFail("not a save") }
        XCTAssertEqual(id, "s1")
        XCTAssertEqual(basis, ProviderAsk.ServerBasis(address: "http://192.168.1.2/v1", revision: "r1"), "the edit took a newer revision")
        XCTAssertTrue(form.vanished(in: []))
        XCTAssertNil(form.saveAsk(servers: []), "an edit of a server that is gone was sent (as a new one)")
        form.invalidate()
        XCTAssertEqual(form.name, "")
        XCTAssertNil(form.saveAsk(servers: later))
        XCTAssertNil(form.checkAsk())
    }

    /// S4R1-M2 (R7). A check's answer is this form's only while the address
    /// is the one it asked about, and only its own press.
    func testCheckAnswerBelongsToItsForm() {
        var form = ServerForm()
        form.address = "http://192.168.1.2/v1"
        let mine = UUID(), other = UUID()
        form.checked(mine)
        let presses = [
            RemoteView.Press(id: other, ask: .provider(ProviderAsk(kind: .serverCheck(address: "http://192.168.1.2/v1"))), at: Date(), outcome: .done(code: "checked", lines: [])),
            RemoteView.Press(id: mine, ask: .provider(ProviderAsk(kind: .serverCheck(address: "http://192.168.1.2/v1"))), at: Date(), outcome: .done(code: "checked", lines: [])),
        ]
        XCTAssertEqual(form.checkResult(in: presses)?.id, mine)
        form.address = "http://192.168.1.3/v1"
        XCTAssertNil(form.checkResult(in: presses), "the check of another address is shown for this one")
        XCTAssertNil(ServerForm().checkResult(in: presses), "another form's check is shown")
    }

    private func signInPress(_ action: String, attempt: String?, at: Date, outcome: RemoteView.Press.Outcome, started: String? = nil) -> RemoteView.Press {
        var press = RemoteView.Press(id: UUID(), ask: .provider(ProviderAsk(kind: .signIn(action: action, attempt: attempt, login: nil))), at: at, outcome: outcome)
        if let started {
            press.reply = ProviderReply(status: nil, state: .object([.init("attempt", .string(started)), .init("url", .string("https://auth.example.invalid/x"))]))
        }
        return press
    }

    /// S4R1-M3 (R4). The computer's document comes first; a start's answer
    /// stands only until a reading taken after it, and never after its
    /// attempt was cancelled or finished; finishing and cancelling offer
    /// nothing to press.
    func testSignInPhaseFollowsTheComputer() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var view = RemoteView()
        view.asOf = t0.addingTimeInterval(-10)
        let start = signInPress("start", attempt: nil, at: t0, outcome: .done(code: "waiting", lines: []), started: "A")
        view.presses = [start]
        XCTAssertEqual(SignInPhase.of(view), .waiting(attempt: "A", url: "https://auth.example.invalid/x"))
        // Cancelled: no Finish or Cancel for A any more, a new start allowed.
        view.presses = [start, signInPress("cancel", attempt: "A", at: t0.addingTimeInterval(5), outcome: .done(code: "cancelled", lines: []))]
        XCTAssertEqual(SignInPhase.of(view), .idle, "a cancelled sign-in is offered again")
        // Finished (or refused as expired): the same.
        view.presses = [start, signInPress("finish", attempt: "A", at: t0.addingTimeInterval(5), outcome: .refused(code: "expired", text: "", lines: []))]
        XCTAssertEqual(SignInPhase.of(view), .idle)
        // A reading after the start without a sign-in: ended (elsewhere, or
        // expired): idle.
        view.presses = [start]
        view.asOf = t0.addingTimeInterval(20)
        XCTAssertEqual(SignInPhase.of(view), .idle, "a sign-in the computer no longer has is offered")
        // The document says it: finishing and cancelling are busy.
        view.signIn = RemoteState.SignIn(attempt: "A", state: "finishing", mode: "paste", expiresAt: nil, url: nil)
        XCTAssertEqual(SignInPhase.of(view), .busy(attempt: "A", state: "finishing"))
        view.signIn = RemoteState.SignIn(attempt: "B", state: "waiting", mode: "paste", expiresAt: nil, url: "https://auth.example.invalid/y")
        XCTAssertEqual(SignInPhase.of(view), .waiting(attempt: "B", url: "https://auth.example.invalid/y"))
    }

    /// S4R1-M4 (R5). An expired request is said as expired, not as a
    /// restart of the computer.
    func testExpiredRequestIsSaidAsExpired() {
        var desk = RemoteDesk()
        desk.turn(to: ChatScope(assistant: "aa", device: "bb", wipe: 0))
        desk.asked(.provider(ProviderAsk(kind: .keyAdd(provider: "openrouter", model: nil), keyed: true)), id: "k1", tag: UUID(), now: 0, sent: true)
        XCTAssertTrue(desk.took(outcome: "k1", state: "expired", ok: nil, code: nil))
        var report = RemoteDesk.Report()
        report.records = desk.records
        XCTAssertEqual(RemoteMapping.view(report).presses.first?.outcome, .expired)
        desk.asked(.stop, id: "s1", tag: UUID(), now: 0, sent: true)
        XCTAssertTrue(desk.took(outcome: "s1", state: "uncertain", ok: nil, code: nil))
        report.records = desk.records
        XCTAssertEqual(RemoteMapping.view(report).presses.last?.outcome, .notKnown)
    }
}
