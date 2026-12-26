import BrigliaLink
import XCTest

/// The QA-fix round after the engine-sync slice (2026-11-28): what the
/// simulator QA pass found, in the model. Each fails on 774714d (run there
/// with -D OLDCODE_QAFIX, whose shims below say what that code did).
final class QAFixModelTests: XCTestCase {
    /// QF1. "Update…" is offered only when the computer knows of an update
    /// to install; every other form of the computer's update line is said
    /// in sentence case, without the CLI's own wording.
    func testUpdateIsOfferedOnlyWhenAnUpdateIsKnown() {
        let none = [
            "update check: never succeeded yet",
            "update checks: off",
            "update checks: OFF (setting unreadable)",
            "update check stale (last success 3d ago)",
            "Briglia 0.2.73 was seen on 2026-11-20; current release information cannot be confirmed",
            "Briglia 0.2.73 published; no build for this platform yet",
            "binary up to date (checked 2h ago)",
            "no release information yet",
            "something the app does not know",
            "",
        ]
        for part in none {
            let line = RemoteMapping.updateLine(part)
            XCTAssertFalse(line.available, "\"\(part)\" offers Update…")
            if part.hasPrefix("update check") || part.hasPrefix("binary") || part.hasPrefix("no release") {
                XCTAssertNotEqual(line.text, part, "\"\(part)\" is shown as the computer wrote it")
                XCTAssertTrue(line.text.first?.isUppercase ?? false, "\"\(line.text)\" is not in sentence case")
            }
        }
        XCTAssertEqual(RemoteMapping.updateLine("update check: never succeeded yet").text, "No successful update check yet.")
        XCTAssertEqual(RemoteMapping.updateLine("something the app does not know").text, "something the app does not know")
        let plain = RemoteMapping.updateLine("Briglia 0.2.73 is available. Send /upgrade to install.")
        XCTAssertTrue(plain.available)
        XCTAssertEqual(plain.text, "Version 0.2.73 is ready to install.")
        let security = RemoteMapping.updateLine("Briglia 0.2.73 is available (includes security fixes). Send /upgrade to install.")
        XCTAssertTrue(security.available)
        XCTAssertEqual(security.text, "Version 0.2.73 is ready to install. It includes security fixes.")
    }

    /// QF2. The words under the relays depend on how many there are: one
    /// relay is never said to cover for another.
    func testRelayWordsDependOnTheCount() {
        let one = RemoteMapping.relaysFooter(count: 1)
        let several = RemoteMapping.relaysFooter(count: 3)
        XCTAssertNotEqual(one, several)
        for words in [one, RemoteMapping.relaysFooter(count: 0)] {
            XCTAssertFalse(words.contains("Several"), "\"\(words)\" claims several relays")
            XCTAssertFalse(words.contains("doesn't matter") || words.contains("still get through"), "\"\(words)\" claims redundancy")
        }
        XCTAssertTrue(several.contains("Several"))
    }

    /// QF3. The sample data's "Forget" does what the words now say (and
    /// what the real link layer does): the pairing ends, the chat stays.
    func testSampleForgetKeepsTheChat() {
        let link = MockLink(scenario: .idle)
        guard let id = link.assistants.first?.id else { return XCTFail("no sample assistant") }
        let before = link.messages(for: id).count
        XCTAssertGreaterThan(before, 0)
        link.forget(assistantID: id, pairing: nil)
        XCTAssertEqual(link.assistants.first { $0.id == id }?.state, .disconnected, "the forgotten assistant is not kept as no longer connected")
        XCTAssertEqual(link.messages(for: id).count, before, "the chat went with the pairing")
    }

    /// QF4. Deleting the kept chat of an assistant no longer connected
    /// removes it; deleting a connected assistant's chat keeps the assistant.
    func testSampleDeleteOfAKeptChatRemovesTheAssistant() {
        let link = MockLink(scenario: .idle)
        guard let id = link.assistants.first?.id else { return XCTFail("no sample assistant") }
        link.deleteChat(assistantID: id)
        XCTAssertNotNil(link.assistants.first { $0.id == id }, "deleting a connected assistant's chat removed the assistant")
        XCTAssertEqual(link.messages(for: id).count, 0)
        let other = MockLink(scenario: .idle)
        other.forget(assistantID: id, pairing: nil)
        XCTAssertNotNil(other.assistants.first { $0.id == id }, "precondition: the forgotten assistant is kept")
        other.deleteChat(assistantID: id)
        XCTAssertNil(other.assistants.first { $0.id == id }, "the kept chat was deleted and the assistant stayed")
    }

    /// QF9 (Q1). After a key was saved, "use now" asks exactly the change
    /// tapping the provider's row asks (one), "keep" asks none.
    func testUseNowAsksOneRouteChangeAndKeepNone() {
        XCTAssertEqual(RemoteMapping.keyNextStep(.use, provider: "openrouter"), [.provider("openrouter")])
        XCTAssertEqual(RemoteMapping.keyNextStep(.use, provider: "opencode"), [.provider("opencode")])
        XCTAssertEqual(RemoteMapping.keyNextStep(.keep, provider: "openrouter"), [])
    }

    /// QF10 (Q2). On OpenCode's key page a refused request names the model;
    /// elsewhere, and for other refusals, the general words stay.
    func testOpenCodeRefusalNamesTheModel() {
        XCTAssertEqual(RemoteMapping.keyRefusalText(provider: "opencode", code: "bad_request"),
                       "Your computer did not accept this key or model name. Check the model name.")
        XCTAssertNil(RemoteMapping.keyRefusalText(provider: "opencode", code: "exists"))
        XCTAssertNil(RemoteMapping.keyRefusalText(provider: "openrouter", code: "bad_request"))
        XCTAssertNil(RemoteMapping.keyRefusalText(provider: "openai", code: "bad_request"))
    }

    /// QF11 (cosmetic). A server and a model are named in a press's title,
    /// and a provider's model by its name when the computer listed it.
    func testNamesInsteadOfIDs() {
        let server = RemoteDesk.Ask.route(RouteChange(change: .server("srv-8b1d3cae"), expect: RemoteState.Route()))
        XCTAssertEqual(RemoteMapping.title(server, serverName: { $0 == "srv-8b1d3cae" ? "Custom endpoint" : nil }), "Switch to Custom endpoint")
        XCTAssertEqual(RemoteMapping.title(server), "Switch to srv-8b1d3cae", "an unknown server keeps its id")
        let model = RemoteDesk.Ask.route(RouteChange(change: .model("openai/gpt-6-luna"), expect: RemoteState.Route()))
        XCTAssertEqual(RemoteMapping.title(model, modelName: { $0 == "openai/gpt-6-luna" ? "GPT-6 Luna" : nil }), "Model: GPT-6 Luna")
        var state = RemoteState(id: "s", version: 1)
        state.providers = [RemoteState.Provider(id: "openrouter", configured: true, active: true, model: "openai/gpt-6-luna")]
        state.models = RemoteState.Models(provider: "openrouter", list: [RemoteState.Model(id: "openai/gpt-6-luna", label: "GPT-6 Luna")])
        XCTAssertEqual(RemoteMapping.providers(state).first?.detail, "GPT-6 Luna")
        state.models = RemoteState.Models(provider: "opencode", list: [RemoteState.Model(id: "openai/gpt-6-luna", label: "GPT-6 Luna")])
        XCTAssertEqual(RemoteMapping.providers(state).first?.detail, "openai/gpt-6-luna", "another provider's list named this one's model")
    }

    /// QF12 (Q3, option A). The computer's refusal of a server or OpenCode
    /// for want of its voice-and-images OpenAI key is said in the app's
    /// words; any other refusal is shown as it came. The matched sentences
    /// are pinned here (and against the CLI by tools/cli-wording-check.sh).
    func testOpenAIKeyRefusalIsSaidInTheAppsWords() {
        let route = RemoteDesk.Ask.route(RouteChange(change: .server("srv-1"), expect: RemoteState.Route()))
        let own = "Your computer needs its OpenAI key for voice and images before it can use this. Add it on the computer, in briglia menu."
        XCTAssertEqual(RemoteMapping.openAIKeyRefusals, [
            "This AI provider needs an OpenAI API key (Briglia reads web pages with it). Add the key first, then choose it.",
            "This lane needs an OpenAI API key (Briglia reads web pages with it). Add the key first, then choose it.",
            "Questo fornitore richiede una chiave API di OpenAI (Briglia la usa per leggere le pagine web). Aggiungi prima la chiave, poi sceglilo.",
        ])
        for sentence in RemoteMapping.openAIKeyRefusals {
            XCTAssertEqual(RemoteMapping.refusalText(route, code: "refused", lines: [sentence]), own)
        }
        let sentence = RemoteMapping.openAIKeyRefusals[0]
        XCTAssertNil(RemoteMapping.refusalText(route, code: "refused", lines: ["Nothing was saved."]), "another refusal is not the app's")
        XCTAssertNil(RemoteMapping.refusalText(route, code: "stale", lines: [sentence]), "another code is not this refusal")
        XCTAssertNil(RemoteMapping.refusalText(route, code: "refused", lines: [sentence, "more"]), "more than the sentence is shown as it came")
        XCTAssertNil(RemoteMapping.refusalText(route, code: "refused", lines: [sentence + " "]), "only the exact sentence is matched")
        XCTAssertNil(RemoteMapping.refusalText(.stop, code: "refused", lines: [sentence]), "only a route change is this refusal")
    }
}

#if OLDCODE_QAFIX
// What 774714d did, for the old-code run: the computer's line as it came,
// with "Update…" always offered; one text under the relays; no choice after
// a saved key (nothing asked); the general refusal words; ids in titles.
extension RemoteMapping {
    enum KeyNextStep { case use, keep }
    static func keyNextStep(_ step: KeyNextStep, provider id: String) -> [RouteChange.Change] { [] }
    static func keyRefusalText(provider id: String, code: String) -> String? { nil }
    static let openAIKeyRefusals = [
        "This lane needs an OpenAI API key (Briglia reads web pages with it). Add the key first, then choose it.",
        "Questo fornitore richiede una chiave API di OpenAI (Briglia la usa per leggere le pagine web). Aggiungi prima la chiave, poi sceglilo.",
    ]
    static func refusalText(_ ask: RemoteDesk.Ask, code: String, lines: [String]) -> String? { nil }
    static func title(_ ask: RemoteDesk.Ask, serverName: (String) -> String? = { _ in nil },
                      modelName: (String) -> String? = { _ in nil }) -> String { title(ask) }
    static func updateLine(_ part: String) -> (text: String, available: Bool) { (part, true) }
    static func relaysFooter(count: Int) -> String {
        L("Relays pass encrypted messages between this phone and your computer. Several are used at once, so one being down doesn't matter.")
    }
}
#endif
