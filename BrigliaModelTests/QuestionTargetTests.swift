import XCTest

/// Codex's review of the app's second slice (2026-11-17), R6:
/// what a question on the screen acts on is decided by the model
/// (`AppStore.stands`, `AssistantTarget`), checked here on the sample
/// data's link. (In a bundle of their own: the model cannot be compiled
/// beside the test peer, `project.yml` says why. The checks of R6 that
/// need the link layer are in `BrigliaTests/RoundTwoSeamTests.swift`.)
final class QuestionTargetTests: XCTestCase {
    /// A question is open about one assistant ("Delete this chat?"). That
    /// assistant goes (the computer erased it), and the next one takes
    /// its place on the screen. The answer to the question does nothing:
    /// it never reaches the chat of the assistant that is on the screen
    /// by then. (Found by Codex: the answer deleted whatever chat was
    /// selected when it was given.) The same for every other question.
    func testAnswerToAQuestionGoesToTheAssistantItWasOpenedForOrNowhere() throws {
        let link = MockLink(scenario: .idle)
        let store = AppStore(link: link)
        let first = try XCTUnwrap(store.current?.id)
        let second = try XCTUnwrap(store.assistants.first { $0.id != first }?.id)
        XCTAssertFalse(link.messages(for: second).isEmpty, "the test's second assistant has no chat")
        let secondName = store.assistants.first { $0.id == second }?.name

        // The question is opened for the first assistant.
        let question = store.target
        XCTAssertEqual(question?.assistant, first)
        XCTAssertTrue(store.stands(question))

        // The first assistant goes; the second is on the screen.
        link.forget(assistantID: first, pairing: nil)
        XCTAssertEqual(store.currentID, second, "the test's second assistant did not take the first one's place")
        XCTAssertFalse(store.stands(question), "a question about an assistant that is gone still stands")

        // Every answer goes nowhere.
        XCTAssertFalse(store.deleteChat(question))
        XCTAssertFalse(link.messages(for: second).isEmpty, "the answer to a question about one assistant deleted another one's chat")
        XCTAssertFalse(store.forget(question))
        XCTAssertTrue(store.assistants.contains { $0.id == second }, "the answer to a question about one assistant forgot another one")
        XCTAssertFalse(store.rename(question, to: "Renamed"))
        XCTAssertEqual(store.assistants.first { $0.id == second }?.name, secondName)
        XCTAssertFalse(store.stop(question))
        XCTAssertFalse(store.removeProvider("openRouter", of: question))
        XCTAssertFalse(store.stands(nil))
        XCTAssertFalse(store.deleteChat(nil))

        // A question about the assistant on the screen is answered.
        let now = store.target
        XCTAssertEqual(now?.assistant, second)
        XCTAssertTrue(store.deleteChat(now))
        XCTAssertTrue(link.messages(for: second).isEmpty)
    }

    /// The same when the assistant is still there and another one was
    /// chosen meanwhile: the question was about the one on the screen
    /// then, and does not stand.
    func testQuestionDoesNotStandWhenAnotherAssistantIsOnTheScreen() throws {
        let link = MockLink(scenario: .idle)
        let store = AppStore(link: link)
        let first = try XCTUnwrap(store.current?.id)
        let other = try XCTUnwrap(store.assistants.first { $0.id != first })
        let question = store.target
        store.select(other)
        XCTAssertFalse(store.stands(question))
        XCTAssertFalse(store.deleteChat(question))
        XCTAssertFalse(link.messages(for: first).isEmpty)
        XCTAssertFalse(link.messages(for: other.id).isEmpty)
    }
}
