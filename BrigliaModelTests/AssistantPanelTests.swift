import XCTest

final class AssistantPanelTests: XCTestCase {
    private typealias Panel = AssistantPanel

    private func link(_ key: String, state: AssistantState = .idle, unread: Int = 0,
                      place: String? = nil) -> Assistant {
        let target = AssistantTarget(assistant: key, pairing: state.isDisconnected ? nil : "phone",
                                     chat: state.isDisconnected ? nil : "chat", place: place ?? "place-\(key)")
        return Assistant(id: key, name: "Bree", computer: "Mac mini", version: "1", state: state,
                         unread: unread, preview: "", accent: .sage, chatTarget: target)
    }

    private func member(_ link: Assistant, slug: String = "ginger", state: Panel.Member.State = .ready,
                        generation: String = "first") -> Panel.Member {
        Panel.Member(profile: link.id, generation: generation, name: link.name,
                     character: slug, state: state, target: link.chatTarget)
    }

    private func computer(_ main: Assistant, extras: [Panel.Member] = [], reachable: Bool = true,
                          canCreate: Bool = true, revision: String = "r1") -> Panel.Computer {
        Panel.Computer(main: main.chatTarget!, name: main.computer, revision: revision,
                       reachable: reachable, canCreate: canCreate, members: [member(main)] + extras)
    }

    func testSameLabelsNeverMergeOrSelectAnotherComputer() throws {
        let a = link("a", unread: 2), b = link("b", unread: 3)
        let panel = Panel(assistants: [a, b], selected: b.chatTarget, computers: [computer(a), computer(b)])
        XCTAssertEqual(panel.sections.map(\.id), [.computer("a"), .computer("b")])
        XCTAssertNotEqual(panel.sections[0].name, panel.sections[1].name)
        XCTAssertEqual(panel.subtitle, panel.sections[1].name)
        XCTAssertEqual(panel.sections.flatMap(\.rows).map(\.selected), [false, true])
        XCTAssertEqual(panel.otherUnread, 2)
        XCTAssertEqual(panel.selection(for: panel.sections[0].rows[0]), a.chatTarget)
        XCTAssertEqual(try XCTUnwrap(panel.sections[1].creation).main, b.chatTarget)
        let reordered = Panel(assistants: [b, a], selected: b.chatTarget, computers: [computer(b), computer(a)])
        XCTAssertEqual(reordered.subtitle, panel.subtitle)
        XCTAssertEqual(reordered.selection(for: panel.sections[0].rows[0]), a.chatTarget)
    }

    func testComputersShowTheirOwnNamesAndNumbersOnlyWhenTwoAreEqual() {
        func named(_ main: Assistant, _ name: String) -> Panel.Computer {
            Panel.Computer(main: main.chatTarget!, name: name, revision: "1", reachable: true, canCreate: true,
                           members: [member(main)])
        }
        let a = link("a"), b = link("b")
        let panel = Panel(assistants: [a, b], selected: a.chatTarget,
                          computers: [named(a, "Anna’s Mac mini"), named(b, "raspberrypi")])
        XCTAssertEqual(panel.sections.map(\.name), ["Anna’s Mac mini", "raspberrypi"])
        XCTAssertEqual(panel.subtitle, "Anna’s Mac mini")
        let renamed = Panel(assistants: [a, b], selected: a.chatTarget,
                            computers: [named(a, "Studio"), named(b, "raspberrypi")])
        XCTAssertEqual(renamed.sections.map(\.id), panel.sections.map(\.id))
        XCTAssertEqual(renamed.current?.id, panel.current?.id)
        XCTAssertEqual(renamed.subtitle, "Studio")
        let equal = Panel(assistants: [a, b], selected: b.chatTarget, computers: [named(a, "Mac"), named(b, "Mac")])
        XCTAssertEqual(equal.sections.map(\.name), ["Mac · 1", "Mac · 2"])
        XCTAssertEqual(equal.subtitle, "Mac · 2")
        let alone = Panel(assistants: [a], selected: a.chatTarget, computers: [named(a, "Studio")])
        XCTAssertNil(alone.subtitle)
    }

    /// A computer whose version sends no list has no name to show.
    func testAnOlderComputerWithoutANameIsNeverNumberedOrNamed() {
        func old(_ key: String) -> Assistant {
            let known = link(key)
            return Assistant(id: key, name: "Bree", computer: "", version: "0.2.86", state: .idle, unread: 0, preview: "",
                             accent: .sage, chatTarget: known.chatTarget)
        }
        let a = old("a"), b = old("b")
        let panel = Panel(assistants: [a, b], selected: b.chatTarget)
        XCTAssertEqual(panel.sections.map(\.name), ["", ""])
        XCTAssertNil(panel.subtitle)
        XCTAssertEqual(panel.current?.target, b.chatTarget)
    }

    func testOldPeerAndUnresolvedLinksStayIndependentAndSelectable() {
        let main = link("a"), legacy = link("b", state: .offline(since: .distantPast))
        let pending = link("c", state: .connecting)
        let panel = Panel(assistants: [legacy, pending, main], selected: legacy.chatTarget, computers: [computer(main)])
        XCTAssertEqual(panel.sections.map(\.id), [.computer("a"), .individual("place-b"), .individual("place-c")])
        let old = panel.sections[1]
        XCTAssertNil(old.creation)
        XCTAssertNil(old.rows[0].portrait)
        XCTAssertEqual(old.rows[0].state, .unreachable)
        XCTAssertEqual(panel.selection(for: old.rows[0]), legacy.chatTarget)
        XCTAssertEqual(panel.sections[2].rows[0].state, .connecting)
        let solo = Panel(assistants: [pending], selected: pending.chatTarget)
        XCTAssertNil(solo.subtitle)
        XCTAssertNil(solo.sections[0].creation)
        XCTAssertEqual(solo.current?.state, .connecting)
    }

    /// Free or working is what an assistant's own chat says: the list may be
    /// from before its task began or ended. Off is what the list says.
    func testOwnChatDecidesBetweenFreeAndWorking() {
        func shown(_ list: Panel.Member.State, chat: AssistantState) -> Panel.State {
            let main = link("a"), extra = link("b", state: chat)
            let panel = Panel(assistants: [main, extra], selected: nil, computers: [computer(main, extras: [member(extra, state: list)])])
            return panel.sections[0].rows[1].state
        }
        let task = AssistantState.working(step: "", since: .distantPast)
        XCTAssertEqual(shown(.working, chat: .idle), .ready)
        XCTAssertEqual(shown(.ready, chat: task), .working)
        XCTAssertEqual(shown(.working, chat: .unknown), .unknown)
        XCTAssertEqual(shown(.working, chat: .connecting), .connecting)
        XCTAssertEqual(shown(.working, chat: .offline(since: .distantPast)), .unreachable)
        XCTAssertEqual(shown(.ready, chat: .unknown), .ready)
        XCTAssertEqual(shown(.off, chat: .idle), .off)
        XCTAssertEqual(shown(.failed, chat: task), .failed)

        // Without a chat on this phone there is only the list.
        let main = link("a")
        let alone = Panel.Member(profile: "b", generation: "first", name: "Work", character: "ginger", state: .working, target: nil)
        XCTAssertEqual(Panel(assistants: [main], selected: nil, computers: [computer(main, extras: [alone])]).sections[0].rows[1].state, .working)
    }

    func testOffRequiresReachableDirectoryAndExtraKeepsWorkingIndependently() {
        let main = link("a")
        let busy = link("b", state: .working(step: "", since: .distantPast))
        let off = link("c", state: .offline(since: .distantPast))
        let extras = [member(busy, state: .working), member(off, state: .off)]
        let up = Panel(assistants: [main, busy, off], selected: main.chatTarget,
                       computers: [computer(main, extras: extras)])
        XCTAssertFalse(up.sections[0].unreachable)
        XCTAssertEqual(up.sections[0].rows.map(\.state), [.ready, .working, .off])
        XCTAssertEqual(up.selection(for: up.sections[0].rows[2]), off.chatTarget)
        XCTAssertNil(up.subtitle)

        let down = Panel(assistants: [main, busy, off], selected: busy.chatTarget,
                         computers: [computer(main, extras: extras, reachable: false)])
        XCTAssertTrue(down.sections[0].unreachable)
        XCTAssertNil(down.sections[0].creation)
        XCTAssertEqual(down.sections[0].rows.map(\.state), [.unreachable, .working, .unreachable])
        XCTAssertEqual(down.selection(for: down.sections[0].rows[1]), busy.chatTarget)
        let stale = Panel(assistants: [link("a", state: .offline(since: .distantPast)), busy, off],
                          selected: nil, computers: [computer(main, extras: extras)])
        XCTAssertTrue(stale.sections[0].unreachable)
        XCTAssertNil(stale.sections[0].creation)
    }

    /// An update waits for all of them. It names one only when that is certain.
    func testOnlyACertainWorkingAssistantIsNamed() {
        let main = link("a")
        func working(_ states: Panel.Member.State...) -> String? {
            let extras = states.enumerated().map { index, state in
                Panel.Member(profile: "p\(index)", generation: "one", name: "Extra \(index)", character: "tofu", state: state, target: nil)
            }
            return Panel(assistants: [main], selected: main.chatTarget, computers: [computer(main, extras: extras)]).sections[0].onlyWorking?.name
        }
        XCTAssertEqual(working(.off, .working, .failed), "Extra 1")
        XCTAssertNil(working(.working, .working))
        XCTAssertNil(working(.working, .unknown))
        XCTAssertNil(working(.off, .ready))
    }

    func testEntryWithoutPairingCannotBorrowSameNamedChat() {
        let main = link("a"), unrelated = link("b")
        let pending = Panel.Member(profile: "extra", generation: "one", name: unrelated.name,
                                   character: "tofu", state: .off, target: nil)
        let panel = Panel(assistants: [main, unrelated], selected: nil,
                          computers: [computer(main, extras: [pending])])
        let row = panel.sections[0].rows[1]
        XCTAssertFalse(row.selected)
        XCTAssertNil(panel.selection(for: row))
        XCTAssertEqual(row.portrait, .tofu)
        XCTAssertEqual(panel.selection(for: panel.sections[1].rows[0]), unrelated.chatTarget)
        XCTAssertTrue(Panel(assistants: [], selected: nil, computers: [computer(main)]).sections.isEmpty)
    }

    func testKeptHistoryWinsOverOldDirectoryAndComesLast() throws {
        let main = link("a"), kept = link("b", state: .disconnected), other = link("c", state: .disconnected)
        let panel = Panel(assistants: [kept, main, other], selected: kept.chatTarget,
                          computers: [computer(main, extras: [member(link("b"))])])
        XCTAssertEqual(panel.sections.map(\.id), [.individual("place-a"), .disconnected])
        let last = try XCTUnwrap(panel.sections.last)
        XCTAssertNil(last.creation)
        XCTAssertEqual(last.rows.map(\.state), [.disconnected, .disconnected])
        XCTAssertEqual(panel.current?.target, kept.chatTarget)
        XCTAssertEqual(panel.selection(for: last.rows[0]), kept.chatTarget)
        XCTAssertNil(panel.subtitle)
    }

    func testStalePlaceProfileGenerationAndCreationRevisionFailClosed() throws {
        let a = link("a"), b = link("b")
        let initial = Panel(assistants: [a, b], selected: a.chatTarget,
                            computers: [computer(a, extras: [member(b)])])
        let tap = initial.sections[0].rows[1]
        let create = try XCTUnwrap(initial.sections[0].creation)
        XCTAssertTrue(initial.permits(create))
        let changed = Panel(assistants: [a, b], selected: a.chatTarget,
                            computers: [computer(a, extras: [member(b, generation: "next")], revision: "r2")])
        XCTAssertNil(changed.selection(for: tap))
        XCTAssertFalse(changed.permits(create))
        let replacement = link("a", place: "new")
        let stale = Panel(assistants: [replacement, b], selected: replacement.chatTarget,
                          computers: [computer(a, extras: [member(b)])])
        XCTAssertNil(stale.selection(for: tap))
        XCTAssertFalse(stale.permits(create))
        XCTAssertNil(stale.current?.portrait)
        let denied = Panel(assistants: [a], selected: a.chatTarget, computers: [computer(a, canCreate: false)])
        XCTAssertFalse(denied.permits(create))
    }

    func testAmbiguousClaimsCannotGrantMembershipOrDuplicateUnread() {
        let a = link("a"), b = link("b"), c = link("c", unread: 7)
        let panel = Panel(assistants: [a, b, c], selected: nil,
                          computers: [computer(a, extras: [member(c)]), computer(b, extras: [member(c)])])
        XCTAssertTrue(panel.sections.allSatisfy { $0.creation == nil })
        XCTAssertEqual(panel.sections.flatMap(\.rows).compactMap(\.target), [a, b, c].compactMap(\.chatTarget))
        XCTAssertEqual(panel.otherUnread, 7)
        XCTAssertTrue(Panel(assistants: [a, a], selected: nil).sections.isEmpty)
    }

    func testBadgeCountsOnlyOtherChatsAndSaturatesWithoutOverflow() {
        let a = link("a", unread: .max), b = link("b", unread: .max), c = link("c", unread: 1)
        let panel = Panel(assistants: [a, b, c], selected: a.chatTarget)
        XCTAssertEqual(panel.otherUnread, Int.max)
        XCTAssertEqual(Panel.badge(panel.otherUnread), "99+")
        XCTAssertEqual(Panel.badge(99), "99")
        XCTAssertNil(Panel.badge(0))
        XCTAssertNil(Panel.badge(-1))
        XCTAssertEqual(Panel(assistants: [a, c], selected: a.chatTarget).otherUnread, 1)
    }

    func testEightAndSixteenUseAllSlugPortraitsPerComputerAndEnforceCapacity() {
        let slugs = ["bree", "ginger", "tofu", "domino", "rigatoni", "hugo", "mango", "verdi"]
        for count in [1, 2] {
            var chats: [Assistant] = []
            var computers: [Panel.Computer] = []
            for index in 0..<count {
                let links = slugs.indices.map { link("\(index)-\($0)", unread: 1) }
                let members = slugs.indices.map { member(links[$0], slug: slugs[$0]) }
                computers.append(Panel.Computer(main: links[0].chatTarget!, name: "Mac", revision: "1",
                                                reachable: true, canCreate: true, members: members))
                chats += links
            }
            let panel = Panel(assistants: chats, selected: chats.last?.chatTarget, computers: computers)
            XCTAssertEqual(panel.sections.count, count)
            XCTAssertEqual(panel.otherUnread, 8 * count - 1)
            XCTAssertEqual(Set(panel.sections.flatMap(\.rows).map(\.id)).count, count * 8)
            for section in panel.sections {
                XCTAssertNil(section.creation)
                XCTAssertEqual(section.rows.compactMap { $0.portrait?.rawValue }, slugs)
            }
        }
        let a = link("a"), b = link("b")
        let unknown = Panel(assistants: [a, b], selected: b.chatTarget,
                            computers: [computer(a, extras: [member(b, slug: "future")])])
        XCTAssertNil(unknown.current?.portrait)
    }

    func testScannerRequiresKnownStateAndNoOtherLiveConnection() {
        XCTAssertFalse(Panel.canScan(isLive: true, stateKnown: false, hasConnection: false))
        XCTAssertFalse(Panel.canScan(isLive: true, stateKnown: true, hasConnection: true))
        XCTAssertTrue(Panel.canScan(isLive: true, stateKnown: true, hasConnection: false))
        XCTAssertTrue(Panel.canScan(isLive: false, stateKnown: true, hasConnection: true))
    }

    @MainActor
    func testKeptChatCanBeSelectedButNotWrittenAndDeletionInvalidatesTap() async throws {
        let store = AppStore(link: MockLink(scenario: .idle))
        let original = try XCTUnwrap(store.target)
        XCTAssertTrue(store.forget(original))
        let panel = Panel(assistants: store.assistants, selected: store.target)
        let kept = try XCTUnwrap(panel.sections.last?.rows.first)
        XCTAssertEqual(kept.state, .disconnected)
        XCTAssertNotEqual(kept.target, original)
        XCTAssertTrue(store.selectChat(panel.selection(for: kept)))
        XCTAssertEqual(store.target, kept.target)
        XCTAssertNil(store.composer(for: kept.target))
        XCTAssertTrue(store.deleteChat(kept.target))
        XCTAssertFalse(store.selectChat(panel.selection(for: kept)))
    }

    @MainActor
    func testOpeningDoesNotReadAndDelayedDemoTapCannotFollowReplacement() async throws {
        let link = MockLink(scenario: .idle)
        let store = AppStore(link: link)
        let original = try XCTUnwrap(store.target)
        let other = try XCTUnwrap(store.assistants.last)
        link.rename(assistantID: other.id, to: try XCTUnwrap(store.current?.name))
        store.composerText = "draft"
        let opened = Panel(assistants: store.assistants, selected: store.target)
        let tap = opened.sections[1].rows[0]
        XCTAssertEqual(opened.current?.name, tap.name)
        XCTAssertEqual(store.target, original)
        XCTAssertEqual(store.assistants.last?.unread, 1)
        link.composerGenerationsForTesting[other.id] = 1
        XCTAssertFalse(store.selectChat(opened.selection(for: tap)))
        link.onChange?()
        let refreshed = Panel(assistants: store.assistants, selected: store.target)
        XCTAssertNil(refreshed.selection(for: tap))
        XCTAssertEqual(refreshed.otherUnread, 1)
        XCTAssertEqual(store.target, original)
        XCTAssertTrue(store.selectChat(refreshed.selection(for: refreshed.sections[1].rows[0])))
        XCTAssertEqual(store.currentID, other.id)
        XCTAssertEqual(store.current?.unread, 0)
        XCTAssertEqual(store.composer(for: original)?.text, "draft")
    }

    /// Who a change of the computer's settings affects: everyone from the
    /// first assistant, only itself from another one, and nothing is said
    /// when there is one assistant or the computer's list is not known.
    func testSettingsReachFollowsTheComputersListAndTheOpenAssistant() {
        let main = link("a")
        var work = link("b")
        work.name = "Work"
        func reach(_ selected: Assistant, _ computers: [Panel.Computer]) -> SettingsReach? {
            SettingsReach(Panel(assistants: [main, work], selected: selected.chatTarget, computers: computers))
        }
        let both = [computer(main, extras: [member(work)])]
        XCTAssertEqual(reach(main, both), .all(count: 2, computer: "Mac mini"))
        XCTAssertEqual(reach(work, both), .only(name: "Work", first: "Bree", count: 2, computer: "Mac mini"))
        XCTAssertEqual(reach(work, both)?.computer, "Mac mini")
        // An assistant can have got its own setting, and the phone isn't told.
        XCTAssertEqual(reach(main, both)?.words, "Changes here also apply to the other assistant on Mac mini, unless it has its own setting.")
        XCTAssertEqual(reach(work, both)?.words, "Changes here apply only to Work, which keeps its own setting from then on. To change the shared one, open the settings of Bree.")
        XCTAssertNil(reach(main, [computer(main)]), "one assistant has nobody else to affect")
        XCTAssertNil(reach(work, []), "a shared name is not a shared computer")
        // An assistant not connected to this phone is affected all the same.
        let waiting = Panel.Member(profile: "c", generation: "first", name: "Home", character: "tofu", state: .off, target: nil)
        XCTAssertEqual(reach(main, [computer(main, extras: [member(work), waiting])]), .all(count: 3, computer: "Mac mini"))
    }

    /// One of several on a computer can't be forgotten alone: a new scan of
    /// that computer would not bring it back.
    func testOnlyAnAssistantAloneOnItsComputerCanBeForgotten() {
        let main = link("a"), work = link("b"), old = link("c")
        func offered(_ selected: Assistant, _ computers: [Panel.Computer]) -> Bool {
            Panel(assistants: [main, work, old], selected: selected.chatTarget, computers: computers).canForgetCurrent
        }
        let both = [computer(main, extras: [member(work)])]
        XCTAssertFalse(offered(main, both))
        XCTAssertFalse(offered(work, both))
        XCTAssertTrue(offered(old, both), "a computer without a list has one assistant")
        XCTAssertTrue(offered(main, [computer(main)]))
    }

    /// A page of the computer's settings says why it stays empty: at once
    /// when no answer can come, after a while when none came.
    func testAnEmptyPageSaysWhyInsteadOfWaitingForever() {
        for state in [Panel.State.off, .failed] {
            XCTAssertTrue(state.unread("Work", late: false)?.contains("Work") == true)
            XCTAssertNotNil(state.halted("Work"))
        }
        XCTAssertNotNil(Panel.State.unreachable.unread("Work", late: false))
        for state in [Panel.State.ready, .working, .unknown, .connecting] {
            XCTAssertNil(state.unread("Work", late: false))
            XCTAssertNotNil(state.unread("Work", late: true))
            XCTAssertNil(state.halted("Work"))
        }
    }
}
