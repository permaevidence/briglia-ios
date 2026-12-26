import BrigliaLink
import XCTest

/// Two running assistants, `a` (open at the start) and `b`, on one phone.
final class NotificationTapTests: XCTestCase {
    private var folder: URL!
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tap-" + UUID().uuidString, isDirectory: true)
        suite = "tap-" + UUID().uuidString
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    @MainActor
    private func open(_ links: ChatFixture) -> AppStore {
        AppStore(link: links.router(), isLive: true, memory: defaults)
    }

    @MainActor
    func testTapOpensTheChatOfItsAssistantAndKeepsWhatWasTyped() throws {
        let links = try ChatFixture()
        let store = open(links)
        let routes = PushRoutes(directory: folder)
        let toA = try XCTUnwrap(routes.route(for: links.a.id)), toB = try XCTUnwrap(routes.route(for: links.b.id))
        XCTAssertNotEqual(toA, toB)
        let tap = NotificationTap(routes: routes)
        tap.follow(store)
        XCTAssertEqual(store.currentID, links.a.id)
        store.composerText = "half a sentence"
        links.b.history.append(ChatMessage(.assistant, at: Date(), "news"))
        links.b.onChange?()
        XCTAssertEqual(store.assistants.first { $0.id == links.b.id }?.unread, 1)

        tap.tapped(toB)
        XCTAssertEqual(store.currentID, links.b.id)
        XCTAssertEqual(store.current?.unread, 0)
        XCTAssertEqual(links.a.draft.text, "half a sentence")
        XCTAssertTrue(links.a.sent.isEmpty)
        tap.tapped(toA)
        XCTAssertEqual(store.currentID, links.a.id)
        XCTAssertEqual(store.composerText, "half a sentence")
    }

    @MainActor
    func testUnknownOrMissingRouteLeavesTheAppWhereItWas() throws {
        let links = try ChatFixture()
        let store = open(links)
        let routes = PushRoutes(directory: folder)
        _ = routes.route(for: links.a.id)
        let tap = NotificationTap(routes: routes)
        tap.follow(store)
        XCTAssertTrue(store.selectChat(store.captureChat(links.b.id)))
        let intent = store.lastChatSelection
        tap.tapped(try XCTUnwrap(PushRoute(String(repeating: "0", count: 32))))
        tap.tapped(nil)
        links.a.onChange?()
        XCTAssertEqual(store.currentID, links.b.id)
        XCTAssertEqual(store.lastChatSelection, intent)
    }

    /// The tap starts the app: it comes before the store, and the store
    /// before the chats.
    @MainActor
    func testTapThatStartsTheAppWaitsForItsChat() throws {
        let links = try ChatFixture()
        let route = try XCTUnwrap(PushRoutes(directory: folder).route(for: links.b.id))
        let tap = NotificationTap(routes: PushRoutes(directory: folder)) // another start: from the file
        tap.tapped(route)
        links.b.state = nil
        links.b.stateKnown = false
        let store = open(links)
        tap.follow(store)
        XCTAssertEqual(store.currentID, links.a.id)
        links.b.state = .idle
        links.b.stateKnown = true
        links.b.onChange?()
        XCTAssertEqual(store.currentID, links.b.id)
        // Only once: the user goes where he likes afterwards.
        XCTAssertTrue(store.selectChat(store.captureChat(links.a.id)))
        links.b.onChange?()
        XCTAssertEqual(store.currentID, links.a.id)
    }

    @MainActor
    func testChatTheUserOpenedAfterTheTapStays() throws {
        let links = try ChatFixture()
        let route = try XCTUnwrap(PushRoutes(directory: folder).route(for: links.b.id))
        let tap = NotificationTap(routes: PushRoutes(directory: folder))
        links.b.state = nil
        links.b.stateKnown = false
        let store = open(links)
        tap.follow(store)
        tap.tapped(route)
        XCTAssertTrue(store.selectChat(store.captureChat(links.a.id)))
        links.b.state = .idle
        links.b.stateKnown = true
        links.b.onChange?()
        XCTAssertEqual(store.currentID, links.a.id)
    }

    @MainActor
    func testAssistantNoLongerConnectedOpensReadOnlyAndAnErasedOneNotAtAll() throws {
        let links = try ChatFixture()
        links.c.state = .idle
        let store = open(links)
        let routes = PushRoutes(directory: folder)
        let toB = try XCTUnwrap(routes.route(for: links.b.id)), toC = try XCTUnwrap(routes.route(for: links.c.id))
        let tap = NotificationTap(routes: routes)
        tap.follow(store)
        links.b.state = .disconnected
        links.b.onChange?()
        links.c.state = nil
        links.c.onChange?()

        tap.tapped(toC)
        XCTAssertEqual(store.currentID, links.a.id)
        tap.tapped(toB)
        XCTAssertEqual(store.currentID, links.b.id)
        XCTAssertEqual(store.current?.state, .disconnected)
        XCTAssertNil(store.composer(for: store.target))
        XCTAssertEqual(store.messages.count, links.b.history.count)
    }

    @MainActor
    func testRoutesThatCannotBeReadJustNowAreAskedAgain() throws {
        let links = try ChatFixture()
        let store = open(links)
        let route = try XCTUnwrap(PushRoutes(directory: folder).route(for: links.b.id))
        let file = folder.appendingPathComponent("routes.json"), aside = folder.appendingPathComponent("aside")
        try FileManager.default.moveItem(at: file, to: aside)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let tap = NotificationTap(routes: PushRoutes(directory: folder))
        tap.follow(store)
        tap.tapped(route)
        XCTAssertEqual(store.currentID, links.a.id)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: aside, to: file)
        links.a.onChange?()
        XCTAssertEqual(store.currentID, links.b.id)
    }

    /// iOS ends the app whenever it likes: the badge of another chat is there
    /// again at the next start, until the chat was read.
    @MainActor
    func testUnreadMarksOutliveTheApp() throws {
        let news = ChatMessage(.assistant, at: Date(), "news")
        func start(_ change: (ChatFixture) -> Void = { _ in }) throws -> (ChatFixture, AppStore) {
            let links = try ChatFixture()
            change(links)
            return (links, open(links))
        }
        func unread(_ store: AppStore, _ id: String) -> Int? { store.assistants.first { $0.id == id }?.unread }

        let (first, before) = try start()
        first.b.history.append(news)
        first.b.onChange?()
        XCTAssertEqual(unread(before, first.b.id), 1)

        let (second, after) = try start { $0.b.history.append(news) }
        XCTAssertEqual(unread(after, second.b.id), 1)
        XCTAssertTrue(after.selectChat(after.captureChat(second.b.id)))

        let (third, last) = try start { $0.b.history.append(news) }
        XCTAssertEqual(unread(last, third.b.id), 0)
    }

    /// The app opens on `a`, but the user tapped an alert of `b`: what is new
    /// in `a` was not seen.
    @MainActor
    func testAlertOfAnotherChatKeepsTheUnreadMarkOfTheOneTheAppOpenedOn() throws {
        let news = ChatMessage(.assistant, at: Date(), "news")
        let earlier = try ChatFixture()
        let before = open(earlier)
        XCTAssertTrue(before.selectChat(before.captureChat(earlier.b.id)))
        earlier.a.history.append(news)
        earlier.a.onChange?()
        XCTAssertEqual(before.assistants.first { $0.id == earlier.a.id }?.unread, 1)
        defaults.removeObject(forKey: "openChat")

        let links = try ChatFixture()
        links.a.history.append(news)
        let routes = PushRoutes(directory: folder)
        let tap = NotificationTap(routes: routes)
        tap.tapped(try XCTUnwrap(routes.route(for: links.b.id)))
        let store = open(links)
        tap.follow(store)
        XCTAssertEqual(store.currentID, links.b.id)
        links.a.onChange?()
        XCTAssertEqual(store.assistants.first { $0.id == links.a.id }?.unread, 1)
    }

    // MARK: The chat that was open last

    /// A first run of the app in which the user opened `b`.
    @MainActor
    private func leaveOpenOnB() throws {
        let links = try ChatFixture()
        let store = open(links)
        XCTAssertTrue(store.selectChat(store.captureChat(links.b.id)))
    }

    @MainActor
    func testAppOpensOnTheChatThatWasOpenLast() throws {
        try leaveOpenOnB()
        let links = try ChatFixture()
        links.b.state = nil // not read from the phone yet
        links.b.stateKnown = false
        let store = open(links)
        XCTAssertEqual(store.currentID, links.a.id)
        let navigation = store.lastNavigation
        links.b.state = .idle
        links.b.stateKnown = true
        links.b.onChange?()
        XCTAssertEqual(store.currentID, links.b.id)
        XCTAssertEqual(store.lastNavigation, navigation, "going back counts as a choice of the user")
        // Nothing is kept where nothing is to be kept.
        let forgetful = AppStore(link: try ChatFixture().router(), isLive: true)
        XCTAssertEqual(forgetful.currentID, links.a.id)
    }

    /// Also when it is only kept to read: beside a connected chat, beside
    /// another kept one, and when the phone has read it a moment later.
    @MainActor
    func testAppOpensOnTheLastChatThoughItIsNoLongerConnected() throws {
        for other in [AssistantState.idle, .disconnected] {
            for late in [false, true] {
                try leaveOpenOnB()
                let links = try ChatFixture()
                links.a.state = other
                links.b.state = late ? nil : .disconnected
                links.b.stateKnown = !late
                let store = open(links)
                if late {
                    XCTAssertEqual(store.currentID, links.a.id)
                    links.b.state = .disconnected
                    links.b.stateKnown = true
                    links.b.onChange?()
                }
                XCTAssertEqual(store.currentID, links.b.id)
                XCTAssertEqual(store.current?.state, .disconnected)
                XCTAssertEqual(links.b.reads, 1, "the phone was not asked to read the chat it goes back to")
                XCTAssertEqual(links.a.reads, 0)
                // Then it is erased: the other chat takes its place.
                links.b.state = nil
                links.b.onChange?()
                XCTAssertEqual(store.currentID, links.a.id)
            }
        }
    }

    @MainActor
    func testAppOpensOnTheFirstConnectedChatWhenTheLastOneIsGone() throws {
        try leaveOpenOnB()
        let links = try ChatFixture()
        links.a.state = .disconnected
        links.b.state = nil
        links.c.state = .idle
        let store = open(links)
        XCTAssertEqual(store.currentID, links.c.id)
        // It comes back later: the user stays where he is.
        links.b.state = .idle
        links.b.onChange?()
        XCTAssertEqual(store.currentID, links.c.id)
    }

    @MainActor
    func testTappedAlertAndChosenChatWinOverTheChatThatWasOpenLast() throws {
        let routes = PushRoutes(directory: folder)
        let cases: [(Bool, AssistantState)] = [(true, .idle), (false, .idle), (true, .disconnected), (false, .disconnected)]
        for (tapped, state) in cases {
            try leaveOpenOnB()
            let links = try ChatFixture()
            links.b.state = nil
            links.b.stateKnown = false
            links.c.state = .idle
            let tap = NotificationTap(routes: routes)
            if tapped { tap.tapped(try XCTUnwrap(routes.route(for: links.c.id))) }
            let store = open(links)
            tap.follow(store)
            if !tapped { XCTAssertTrue(store.selectChat(store.captureChat(links.c.id))) }
            XCTAssertEqual(store.currentID, links.c.id)
            links.b.state = state
            links.b.stateKnown = true
            links.b.onChange?()
            XCTAssertEqual(store.currentID, links.c.id)
        }
    }
}
