import XCTest

/// The app's fourth slice, in the model: what the screens show of the
/// computer's providers, servers and logins, and of what came of a press.
final class ProviderMappingTests: XCTestCase {
    /// S4-M1. The computer's providers, servers and ChatGPT logins reach the
    /// screens; a key is shown as four characters at most.
    func testProvidersServersAndLoginsReachTheView() {
        var state = RemoteState(id: "x", version: 1)
        var openRouter = RemoteState.Provider(id: "openrouter", configured: true, active: true)
        openRouter.keySet = true
        openRouter.keyLastFour = "WXYZ"
        var chatGPT = RemoteState.Provider(id: "chatgpt", configured: true)
        chatGPT.logins = [RemoteState.Login(route: "official", client: "c1", generation: 3, login: "signed_in", selected: false, plan: nil)]
        chatGPT.signIn = RemoteState.SignIn(attempt: "a1", state: "waiting", mode: "paste", expiresAt: nil, url: "https://auth.example.invalid/x")
        state.providers = [openRouter, chatGPT]
        state.servers = [RemoteState.Server(id: "s1", name: "Box", address: "http://192.168.1.2/v1", model: "m", responses: false,
                                            keySet: false, keyLastFour: nil, revision: "r1", active: false, effort: nil, pending: nil)]
        var report = RemoteDesk.Report()
        report.state = state
        let view = RemoteMapping.view(report)
        XCTAssertEqual(view.providerEntries.map(\.id), ["openrouter", "chatgpt"])
        XCTAssertEqual(view.servers.map(\.id), ["s1"])
        XCTAssertEqual(view.chatGPTLogins.first?.generation, 3)
        XCTAssertEqual(view.signIn?.attempt, "a1")
        XCTAssertEqual(RemoteMapping.keyLine(true, "WXYZ"), "••••WXYZ")
        XCTAssertEqual(RemoteMapping.keyLine(true, nil), "••••")
        XCTAssertEqual(RemoteMapping.keyLine(false, "WXYZ"), L("No key"))
    }

    /// S4-M2. The computer's codes for keys, servers and sign-in each have
    /// the app's own words (never a provider's text), and a press keeps the
    /// computer's status and state.
    func testCodesHaveTheAppsWords() {
        let codes = ["key_refused", "no_credit", "model_unavailable", "timed_out", "unreachable", "exists", "not_found", "insecure_address",
                     "bad_name", "servers_full", "servers_damaged", "busy", "already_waiting", "bad_address", "plan_usage_off",
                     "browser_error", "expired", "cancelled", "switch_first", "last_provider", "conflict"]
        let generic = RemoteMapping.words(for: "something-new")
        for code in codes { XCTAssertNotEqual(RemoteMapping.words(for: code), generic, "\(code) has no words of its own") }
        XCTAssertEqual(Set(codes.map(RemoteMapping.words(for:))).count, codes.count, "two codes share their words")
        var report = RemoteDesk.Report()
        report.records = [RemoteDesk.Record(
            id: "p1", tag: UUID(), ask: .provider(ProviderAsk(kind: .serverCheck(address: "http://a/v1"))), at: 0,
            phase: .done(ok: true, code: "checked", lines: []), reply: ProviderReply(status: nil, state: nil))]
        XCTAssertNotNil(RemoteMapping.view(report).presses.first?.reply)
        XCTAssertEqual(RemoteMapping.outcome(.noAnswer), .noAnswer)
    }

    /// ChatGPT as the computer does it: one account, each assistant its own
    /// choice; the login in use cannot be signed out; another account is
    /// chosen on the computer.
    func testChatGPTsWordsSayWhatTheComputerDoes() {
        let work = SettingsReach.only(name: "Work", first: "Bree", count: 4, computer: "Mac mini")
        let sharing = RemoteMapping.chatGPTSharing(work, assistant: "Work")
        XCTAssertTrue(sharing.contains("Mac mini") && sharing.contains("changes only Work"), sharing)

        func login(_ route: String, _ state: String, selected: Bool) -> RemoteState.Login {
            RemoteState.Login(route: route, client: "c1", generation: 3, login: state, selected: selected, plan: nil)
        }
        XCTAssertTrue(RemoteMapping.mustSwitchBeforeSigningOut(login("official", "signed_in", selected: true)))
        XCTAssertTrue(RemoteMapping.mustSwitchBeforeSigningOut(login("computer", "signed_in", selected: true)))
        XCTAssertFalse(RemoteMapping.mustSwitchBeforeSigningOut(login("official", "signed_in", selected: false)))
        XCTAssertFalse(RemoteMapping.mustSwitchBeforeSigningOut(login("official", "sign_in_required", selected: true)))

        // Signing out switches nobody to another provider; removing one does.
        let logout = ProviderAsk.Kind.signIn(action: "logout", attempt: nil, login: ProviderAsk.Login(client: "c1", generation: 3))
        let removal = RemoteMapping.removalConsequence(.remove(provider: "openrouter", server: nil, revision: "r"), reach: work)
        XCTAssertTrue(removal.contains("switches to another one"))
        for kind in [logout, .computerLogin(action: "logout", generation: 3)] {
            XCTAssertTrue(RemoteMapping.removalConsequence(kind, reach: work).contains("Assistants that use it stop answering"))
            XCTAssertFalse(RemoteMapping.removalConsequence(kind, reach: nil).contains("switches"))
        }

        XCTAssertFalse(RemoteMapping.hasSavedChatGPTAccount([login("computer", "signed_in", selected: false)]))
        XCTAssertTrue(RemoteMapping.hasSavedChatGPTAccount([login("official", "signed_out", selected: false)]))
        func failure(_ action: String, _ code: String, saved: Bool = true) -> String? {
            RemoteMapping.signInFailure(.provider(ProviderAsk(kind: .signIn(action: action, attempt: nil, login: nil))), code: code, accountSaved: saved)
        }
        for code in ["refused", "error"] {
            XCTAssertTrue(failure("start", code)?.contains("could not be started") == true)
            XCTAssertTrue(failure("finish", code)?.contains("a different ChatGPT account") == true)
            XCTAssertNil(failure("finish", code, saved: false))
            XCTAssertNil(failure("logout", code), "a sign-out speaks of a sign-in")
        }
        XCTAssertNil(failure("finish", "expired"), "a named reason lost its own words")
    }
}
