import XCTest

final class ChatWindowTests: XCTestCase {
    private let messages = (0..<145).map { ChatMessage(.assistant, at: Date(), String($0)) }

    func testInitialShortAndLongHistories() {
        let short = Array(messages.prefix(25))
        XCTAssertEqual(ChatWindow(place: "a", messages: short).first, short.first?.id)
        let window = ChatWindow(place: "a", messages: messages)
        XCTAssertEqual(window.shown(in: messages).count, 60)
        XCTAssertEqual(window.first, messages[85].id)
    }

    func testAppendKeepsFirstShown() {
        let window = ChatWindow(place: "a", messages: Array(messages.prefix(80)))
        let updated = window.resolved(place: "a", messages: messages)
        XCTAssertEqual(updated.first, messages[20].id)
        XCTAssertEqual(updated.shown(in: messages).count, 125)
    }

    func testEarlierBySixtyThenToStartAndNoFurther() {
        var window = ChatWindow(place: "a", messages: messages)
        window.showEarlier(in: messages)
        XCTAssertEqual(window.shown(in: messages).startIndex, 25)
        window.showEarlier(in: messages)
        XCTAssertEqual(window.first, messages.first?.id)
        window.showEarlier(in: messages)
        XCTAssertEqual(window.shown(in: messages).count, 145)
    }

    func testMissingFirstOrEmptiedChatStartsOver() {
        var window = ChatWindow(place: "a", messages: messages)
        window.showEarlier(in: messages)
        var remaining = messages
        remaining.remove(at: 25)
        XCTAssertEqual(window.resolved(place: "a", messages: remaining).first, messages[85].id)
        let empty = window.resolved(place: "a", messages: [])
        XCTAssertNil(empty.first)
        XCTAssertEqual(empty.resolved(place: "a", messages: messages).first, messages[85].id)
    }

    func testNewChatResetsEvenWithOverlappingHistory() {
        var window = ChatWindow(place: "a", messages: messages)
        window.showEarlier(in: messages)
        XCTAssertEqual(window.resolved(place: "b", messages: messages).first, messages[85].id)
    }

    func testScrollToWidensOnlyForValidEarlierIndex() {
        for (index, start) in [(7, 7), (0, 0), (111, 85), (-1, 85), (145, 85)] {
            XCTAssertEqual(ChatWindow(place: "a", messages: messages, scrollTo: index).first, messages[start].id)
        }
    }
}

final class LocalSendTests: XCTestCase {
    @MainActor
    func testSendSignalsBelongToTheirPlaceAndRepeatForRetry() throws {
        let link = MockLink(scenario: .offline)
        let store = AppStore(link: link)
        let place = store.composerPlace
        store.send(Draft(text: "First"))
        let first = try XCTUnwrap(store.localSend)
        XCTAssertEqual(first.place, place)

        store.composerText = "Second"
        XCTAssertEqual(store.localSend, first)
        store.sendComposed()
        let second = try XCTUnwrap(store.localSend)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(second.place, place)

        var failed = try XCTUnwrap(store.messages.last)
        failed.delivery = .failed
        store.retry(failed)
        let retry = try XCTUnwrap(store.localSend)
        XCTAssertNotEqual(retry, second)
        XCTAssertEqual(retry.place, place)

        link.chatIDsForTesting[store.currentID] = "replacement"
        store.sendRecording(nil) // The sample link sends a voice note.
        XCTAssertNotEqual(store.localSend?.place, place)
        XCTAssertEqual(store.localSend?.place, store.composerPlace)
    }

    @MainActor
    func testOnlyCompletedRecordingSignalsSend() {
        let store = AppStore(link: MockLink(scenario: .offline), isLive: true)
        let note = PickedFile(data: Data([1]), name: "voice.ogg", mime: "audio/ogg", kind: .voice)
        let cancelled = store.beginRecording()
        store.cancelRecording()
        XCTAssertFalse(store.finishRecording(note, origin: cancelled))
        XCTAssertTrue(store.finishRecording(nil, origin: store.beginRecording()))
        XCTAssertNil(store.localSend)
        XCTAssertTrue(store.finishRecording(note, origin: store.beginRecording()))
        XCTAssertEqual(store.localSend?.place, store.composerPlace)
    }
}
