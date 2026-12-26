import BrigliaLink
import XCTest

/// Codex's review of the app's fourth slice, round 2: R3's
/// first load and R4's evidence order, in the pages' pure state.
final class SliceFourRoundTwoModelTests: XCTestCase {
    private func signInPress(_ action: String, attempt: String?, at: Date, outcome: RemoteView.Press.Outcome, started: String? = nil) -> RemoteView.Press {
        var press = RemoteView.Press(id: UUID(), ask: .provider(ProviderAsk(kind: .signIn(action: action, attempt: attempt, login: nil))), at: at, outcome: outcome)
        if let started {
            press.reply = ProviderReply(status: nil, state: .object([.init("attempt", .string(started)), .init("url", .string("https://auth.example.invalid/x"))]))
        }
        return press
    }

    /// S4R2-M1 (R4). A document read before a cancel or a finish of attempt A
    /// settled does not bring A back: the settled answer retires it. A newer
    /// attempt B in a document read later stands.
    func testSettledAnswerRetiresAnOlderDocumentsAttempt() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var view = RemoteView()
        view.asOf = t0
        view.signIn = RemoteState.SignIn(attempt: "A", state: "waiting", mode: "paste", expiresAt: nil, url: "https://auth.example.invalid/a")
        view.presses = [signInPress("cancel", attempt: "A", at: t0.addingTimeInterval(5), outcome: .done(code: "cancelled", lines: []))]
        XCTAssertEqual(SignInPhase.of(view), .idle, "a cancelled attempt is offered again from an older document")
        view.presses = [signInPress("finish", attempt: "A", at: t0.addingTimeInterval(5), outcome: .done(code: "applied", lines: []))]
        XCTAssertEqual(SignInPhase.of(view), .idle, "a finished attempt is offered again from an older document")
        view.signIn = RemoteState.SignIn(attempt: "A", state: "finishing", mode: "paste", expiresAt: nil, url: nil)
        XCTAssertEqual(SignInPhase.of(view), .idle, "a finished attempt is shown as finishing from an older document")
        // A newer attempt B, read after: it stands.
        view.signIn = RemoteState.SignIn(attempt: "B", state: "waiting", mode: "paste", expiresAt: nil, url: "https://auth.example.invalid/b")
        view.asOf = t0.addingTimeInterval(10)
        XCTAssertEqual(SignInPhase.of(view), .waiting(attempt: "B", url: "https://auth.example.invalid/b"))
    }

    /// S4R2-M2 (R4). A finish refused because the pasted address is not the
    /// attempt's (`bad_address`) leaves the attempt waiting, as the computer
    /// keeps it (`PhoneSignIn.finish`): it can be pasted again.
    func testRetryableRefusalKeepsTheAttempt() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var view = RemoteView()
        view.asOf = t0.addingTimeInterval(-10)
        let start = signInPress("start", attempt: nil, at: t0, outcome: .done(code: "waiting", lines: []), started: "A")
        view.presses = [start, signInPress("finish", attempt: "A", at: t0.addingTimeInterval(5),
                                           outcome: .refused(code: "bad_address", text: "", lines: []))]
        XCTAssertEqual(SignInPhase.of(view), .waiting(attempt: "A", url: "https://auth.example.invalid/x"),
                       "a finish the computer refused only for its address ended the attempt on the phone")
    }

    /// A tick only once the sign-in worked: not while it waits, not after it
    /// was cancelled or expired. A failure is always said.
    func testSignInShowsATickOnlyOnceItWorked() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var view = RemoteView()
        view.asOf = t0.addingTimeInterval(-10)
        func after(_ presses: RemoteView.Press...) -> RemoteView.Press.Outcome? {
            view.presses = presses
            return SignInPhase.note(view)?.outcome
        }
        func finish(_ outcome: RemoteView.Press.Outcome) -> RemoteView.Press { signInPress("finish", attempt: "A", at: t0.addingTimeInterval(5), outcome: outcome) }
        let start = signInPress("start", attempt: nil, at: t0, outcome: .done(code: "waiting", lines: nil), started: "A")
        XCTAssertEqual(after(signInPress("start", attempt: nil, at: t0, outcome: .waiting)), .waiting)
        XCTAssertNil(after(start), "a tick while the sign-in waits")
        // Worked: at once, when the task is done, or saved without a switch.
        for code in ["applied", "pending", "saved"] {
            XCTAssertEqual(after(start, finish(.done(code: code, lines: nil))), .done(code: code, lines: nil), "a sign-in that worked has no tick")
        }
        // Failed, also when the address can be pasted again.
        for code in ["bad_address", "expired", "refused"] {
            let refused = RemoteView.Press.Outcome.refused(code: code, text: "", lines: [])
            XCTAssertEqual(after(start, finish(refused)), refused, "a sign-in that failed says nothing")
        }
        XCTAssertNil(after(start, signInPress("cancel", attempt: "A", at: t0.addingTimeInterval(5), outcome: .done(code: "cancelled", lines: nil))),
                     "a tick for a cancelled sign-in")
        // Another account: the first one's tick does not stand for the second.
        let second = signInPress("start", attempt: nil, at: t0.addingTimeInterval(9), outcome: .done(code: "waiting", lines: nil), started: "B")
        XCTAssertNil(after(start, finish(.done(code: "applied", lines: nil)), second), "the first sign-in's tick while the second waits")
        // Read later, and nothing waits any more: it expired.
        view.asOf = t0.addingTimeInterval(600)
        XCTAssertEqual(SignInPhase.of(view), .idle)
        XCTAssertNil(after(start), "a tick for a sign-in that expired")
        // One begun on the computer waits: no tick of an earlier one.
        view.signIn = RemoteState.SignIn(attempt: "C", state: "waiting", mode: "paste", expiresAt: nil, url: nil)
        XCTAssertNil(after(start, finish(.done(code: "applied", lines: nil))), "an earlier sign-in's tick while another waits")
    }

    /// S4R2-M3 (R3). The page asked to edit a server that is not in the list
    /// it loaded (removed meanwhile, or the list unreadable): the form is that
    /// edit, unavailable, and never a new server.
    func testMissingEditTargetIsNeverANewServer() {
        var form = ServerForm.forPage(requested: "s1", servers: [])
        form.name = "Box"
        form.address = "http://192.168.1.2/v1"
        form.model = "m"
        XCTAssertNil(form.saveAsk(servers: []), "an edit whose server was missing at first load was sent (as a new one)")
        XCTAssertTrue(form.vanished(in: []))
        // The server comes back in a later document: the form still has no
        // basis to edit it against, so it stays unavailable (it is opened
        // again to load it).
        let back = [RemoteState.Server(id: "s1", name: "Box", address: "http://192.168.1.2/v1", model: "m", responses: false, keySet: false,
                                       keyLastFour: nil, revision: "r2", active: false, effort: nil, pending: nil)]
        XCTAssertTrue(form.vanished(in: back), "an edit with no basis counts as available once its server is listed")
        XCTAssertNil(form.saveAsk(servers: back))
        var unreadable = ServerForm.forPage(requested: "s1", servers: nil)
        unreadable.name = "Box"
        unreadable.address = "http://192.168.1.2/v1"
        unreadable.model = "m"
        XCTAssertNil(unreadable.saveAsk(servers: []))
        // Asked for no edit: a new server, as before.
        var fresh = ServerForm.forPage(requested: nil, servers: [])
        fresh.name = "Box"
        fresh.address = "http://192.168.1.2/v1"
        fresh.model = "m"
        XCTAssertNotNil(fresh.saveAsk(servers: []))
    }

    /// S4R2-M4 (R4). A reading asked before the start, which arrived after
    /// the start's answer and has no sign-in, does not retire the start's
    /// answer: it says nothing of what came after it was asked.
    func testReadingAskedBeforeTheStartDoesNotRetireIt() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var view = RemoteView()
        view.stateAskedAt = t0.addingTimeInterval(-1)
        view.asOf = t0.addingTimeInterval(5)
        view.presses = [signInPress("start", attempt: nil, at: t0, outcome: .done(code: "waiting", lines: []), started: "A")]
        XCTAssertEqual(SignInPhase.of(view), .waiting(attempt: "A", url: "https://auth.example.invalid/x"),
                       "a reading asked before the start retired its answer")
        // One asked after the start (and without a sign-in) does.
        view.stateAskedAt = t0.addingTimeInterval(1)
        XCTAssertEqual(SignInPhase.of(view), .idle)
    }

    /// S4R2-M5 (R4). The desk keeps when the reading it took was asked for.
    func testDeskKeepsWhenAReadingWasAsked() throws {
        var desk = RemoteDesk()
        desk.turn(to: ChatScope(assistant: "aa", device: "bb", wipe: 0))
        desk.asking("q1", now: 100)
        let answer = try ControlMessage(.state, [.init("id", .string("q1")), .init("v", .integer(1)), .init("sections", .object([]))])
        XCTAssertTrue(desk.took(state: answer, now: 500))
        XCTAssertEqual(desk.report.stateAskedAt, 100)
        XCTAssertEqual(desk.report.stateAt, 500)
    }
}
