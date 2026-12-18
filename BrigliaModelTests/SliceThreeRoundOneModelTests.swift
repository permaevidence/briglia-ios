import BrigliaLink
import XCTest

/// Codex's review of the app's third slice, round 1: R2 in the model, R3 and
/// the phone identity note.
final class SliceThreeRoundOneModelTests: XCTestCase {
    /// S3R1-M1 (R2). A question for the computer stands only in the chat it
    /// was opened in; a question about the assistant (delete this chat)
    /// keeps its assistant-wide rule.
    func testQuestionStandsOnlyInItsChat() throws {
        let link = MockLink(scenario: .idle)
        let store = AppStore(link: link)
        let id = try XCTUnwrap(store.current?.id)
        link.chatIDsForTesting[id] = "chat-0"
        let question = store.target
        XCTAssertEqual(question?.chat, "chat-0")
        XCTAssertTrue(store.standsInChat(question))
        link.chatIDsForTesting[id] = "chat-1"
        XCTAssertFalse(store.standsInChat(question), "a question of the chat before stands in the new one")
        XCTAssertTrue(store.stands(question), "the assistant-wide rule changed")
        XCTAssertNil(store.act(.stop, for: question))
    }

    /// S3R1-4 (R1). A request whose save was not known is settled from the
    /// link's file: waiting when the file holds it, not sent when it does not;
    /// a late answer from the computer settles either.
    func testUnsureIsSettledToNotSentWhenTheFileDoesNotHoldIt() {
        var desk = RemoteDesk()
        desk.turn(to: ChatScope(assistant: "aa", device: "bb", wipe: 0))
        desk.asked(.stop, id: "s1", tag: UUID(), now: 0, phase: .unsure)
        desk.asked(.stop, id: "s2", tag: UUID(), now: 0, phase: .unsure)
        desk.settleUnsure(waiting: ["s2"])
        XCTAssertEqual(desk.records.map(\.phase), [.notSent, .waiting])
        // A late answer is the truth, also about one shown as not sent.
        XCTAssertTrue(desk.took(outcome: "s1", state: "result", ok: true, code: "done"))
        XCTAssertEqual(desk.records[0].phase, .done(ok: true, code: "done", lines: nil))
    }

    /// S3R1-M2 (R3). A section the computer left out, and a member it did
    /// not give, are not known: no value of the prototype stands in.
    func testOmittedAndMissingValuesAreNotKnown() {
        var state = RemoteState(id: "x", version: 1)
        state.omitted = ["settings"]
        var report = RemoteDesk.Report()
        report.state = state
        var view = RemoteMapping.view(report)
        XCTAssertTrue(view.loaded)
        XCTAssertNil(view.settings, "an omitted section has values")
        XCTAssertEqual(view.omitted, ["settings"])
        state.omitted = []
        state.settings = RemoteState.Settings(keepSummaries: "10")
        report.state = state
        view = RemoteMapping.view(report)
        XCTAssertNil(view.settings?.helpers, "a switch the computer did not give has a value")
        XCTAssertNil(view.working, "activity the computer did not give is read as idle")
    }

    /// S3R1-M3 (R3). The CLI's "—/250k" (no request yet) is not measured,
    /// and before any document nothing is measured.
    func testUnmeasuredMemoryIsNotZero() {
        var state = RemoteState(id: "x", version: 1)
        state.status = RemoteState.readStatus(.object([.init("memory", .string("📊 Context: —/250k"))]))
        var report = RemoteDesk.Report()
        report.state = state
        let snapshot = RemoteMapping.status(RemoteMapping.view(report), relaysOnline: 1, relaysTotal: 1)
        XCTAssertFalse(snapshot.memoryMeasured, "memory the computer has not measured is shown as measured")
        XCTAssertFalse(RemoteMapping.status(nil, relaysOnline: 1, relaysTotal: 1).memoryMeasured)
        XCTAssertNil(state.status?.working)
    }

    /// S3R1-M4 (note). Two phones of the same name are two rows.
    func testPhonesOfTheSameNameAreTwoRows() {
        let one = RemoteView.Phone(name: "iPhone", pairedAt: Date(timeIntervalSince1970: 1), thisPhone: false, connected: true)
        let two = RemoteView.Phone(name: "iPhone", pairedAt: Date(timeIntervalSince1970: 2), thisPhone: false, connected: false)
        XCTAssertNotEqual(one.id, two.id)
    }
}
